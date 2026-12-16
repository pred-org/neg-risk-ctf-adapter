// SPDX-License-Identifier: MIT
pragma solidity 0.8.19;

import {ReentrancyGuard} from "openzeppelin-contracts/security/ReentrancyGuard.sol";
import {IERC20} from "openzeppelin-contracts/token/ERC20/IERC20.sol";
import {ERC1155TokenReceiver} from "lib/solmate/src/tokens/ERC1155.sol";
import {IConditionalTokens} from "./interfaces/IConditionalTokens.sol";
import {INegRiskAdapter} from "./interfaces/INegRiskAdapter.sol";
import {NegRiskOperator} from "./NegRiskOperator.sol";
import {IRevNegRiskAdapter} from "./interfaces/IRevNegRiskAdapter.sol";
import {WrappedCollateral} from "src/WrappedCollateral.sol";
import {NegRiskIdLib} from "./libraries/NegRiskIdLib.sol";
import {AssetOperations} from "lib/ctf-exchange/src/exchange/mixins/AssetOperations.sol";
import {IAssets} from "lib/ctf-exchange/src/exchange/interfaces/IAssets.sol";
import {ICTFExchange} from "src/interfaces/ICTFExchange.sol";
import {ICrossMatchingAdapter} from "./interfaces/ICrossMatchingAdapter.sol";
import {Helpers} from "src/libraries/Helpers.sol";
import {MarketData, MarketDataLib} from "src/types/MarketData.sol";
import {OrderIntent, Order, Side, Intent} from "lib/ctf-exchange/src/exchange/libraries/OrderStructs.sol";
import {ITradingEE} from "lib/ctf-exchange/src/exchange/interfaces/ITrading.sol";
import {IFeesEE} from "lib/ctf-exchange/src/exchange/interfaces/IFees.sol";
import {CalculatorHelper} from "lib/ctf-exchange/src/exchange/libraries/CalculatorHelper.sol";
import {Auth} from "lib/ctf-exchange/src/exchange/mixins/Auth.sol";
import {Pausable} from "lib/ctf-exchange/src/exchange/mixins/Pausable.sol";

/*
 * Cross-matching adapter for NegRisk events.
 * - Input: ctf-exchange Order[] (with .side BUY/SELL and .tokenId)
 * - Assumptions: BUY == buy YES, SELL == sell NO (this adapter reverts otherwise)
 * - Derives:
 *    * buyer funders from order.maker (USDC source)
 *    * seller funders from order.maker (NO source)
 *    * shares from order.quantity per side
 *    * unit price (USDC/share) from order.price
 *
 * Uses pivot index 0 (no external field) via neg.getQuestionId(marketId, 0).
 */

contract CrossMatchingAdapter is ReentrancyGuard, ERC1155TokenReceiver, AssetOperations, ICrossMatchingAdapter, Auth, Pausable, IFeesEE {
    // constants
    uint256  constant ONE = 1e6; // fixed-point for price (6 decimals to match USDC)

    NegRiskOperator public immutable negOperator;
    INegRiskAdapter public immutable neg;
    IRevNegRiskAdapter public immutable revNeg;
    IConditionalTokens public immutable ctf;
    ICTFExchange public immutable ctfExchange;
    WrappedCollateral public immutable wcol; // wrapped USDC
    IERC20 public immutable usdc;

    /// @notice The address that receives every fee the adapter collects
    address internal feeReceiver;

    constructor(NegRiskOperator negOperator_, ICTFExchange ctfExchange_, IRevNegRiskAdapter revNeg_, address feeReceiver_) {
        negOperator = negOperator_;
        revNeg = revNeg_;
        neg  = INegRiskAdapter(address(negOperator_.nrAdapter()));
        ctfExchange = ctfExchange_;
        ctf  = IConditionalTokens(neg.ctf());
        wcol = WrappedCollateral(neg.wcol());
        usdc = IERC20(address(neg.col()));
        
        // Approve CTF contract to transfer WCOL on our behalf
        wcol.approve(address(ctf), type(uint256).max);
        usdc.approve(address(neg), type(uint256).max);
        usdc.approve(address(wcol), type(uint256).max);

        ctf.setApprovalForAll(address(revNeg), true);
        ctf.setApprovalForAll(address(neg), true);

        _setFeeReceiver(feeReceiver_);
    }
    
    struct Parsed {
        address maker;
        Side side;
        uint256 tokenId;
        uint256 priceQ6;    
        uint256 payAmount;    // = shares * price; a LONG BUY taker's is set to its cost (_recordTakerBuy)
        uint256 counterPayAmount; // = shares * (1 - price); a SHORT BUY taker's is set to its cost (_recordTakerBuy)
        bytes32 questionId;     
        uint256 feeAmount;     // fee amount
        uint256 makingAmount; // making amount
        uint256 takingAmount; // taking amount
        bytes32 orderHash;
    }

    /// @notice Modifier to check that the orders cover exactly the market's unresolved questions
    /// @param marketId The market ID to check
    /// @param takerOrder The taker order
    /// @param makerOrders Array of maker orders
    modifier allUnresolvedQuestionsPresent(
        bytes32 marketId,
        OrderIntent calldata takerOrder,
        OrderIntent[] calldata makerOrders
    ) {
        validateAllUnresolvedQuestionsPresentLength(marketId, takerOrder, makerOrders);
        _;
    }

    /// @dev The orders (taker included) must cover exactly the market's unresolved questions: one order per
    /// unresolved question, none on a resolved question, none twice, none from another market. A market that is
    /// already determined (a question resolved YES) is rejected: its other questions can only resolve NO but stay
    /// open on the CTF until each is reported, and a LONG split would leave the winner's YES in the adapter.
    function validateAllUnresolvedQuestionsPresentLength(
        bytes32 marketId,
        OrderIntent calldata takerOrder,
        OrderIntent[] calldata makerOrders
    ) internal view {
        // One read for both the determined flag and the question count (they share a storage word)
        MarketData md = MarketData.wrap(INegRiskAdapter.MarketData.unwrap(neg.getMarketData(marketId)));
        if (MarketDataLib.determined(md)) revert MarketAlreadyDetermined();
        uint256 questionCount = MarketDataLib.questionCount(md);
        uint256 unresolved; // bit i set: question i is unresolved
        for (uint256 i = 0; i < questionCount; i++) {
            bytes32 questionId = NegRiskIdLib.getQuestionId(marketId, uint8(i));
            if (_isQuestionUnresolved(questionId)) {
                unresolved |= 1 << i;
            }
        }

        uint256 covered = _questionBit(marketId, takerOrder.order.questionId);
        for (uint256 i = 0; i < makerOrders.length; i++) {
            uint256 bit = _questionBit(marketId, makerOrders[i].order.questionId);
            // Two orders on the same question
            if (covered & bit != 0) revert MissingUnresolvedQuestion();
            covered |= bit;
        }
        // For unresolved questions, we need exactly one order per question
        if (covered != unresolved) revert MissingUnresolvedQuestion();
    }

    /// @dev The question as one bit of its market's question set; reverts if it belongs to another market
    function _questionBit(bytes32 marketId, bytes32 questionId) internal pure returns (uint256) {
        if (NegRiskIdLib.getMarketId(questionId) != marketId) revert MissingUnresolvedQuestion();
        return 1 << NegRiskIdLib.getQuestionIndex(questionId);
    }

    /// @notice Internal function to check if a question is unresolved using NegRiskOperator
    /// @param questionId The question ID to check
    /// @return true if the question is unresolved, false if resolved
    function _isQuestionUnresolved(bytes32 questionId) internal view returns (bool) {
        bytes32 conditionId = neg.getConditionId(questionId);
        return ctf.payoutDenominator(conditionId) == 0;
    }

    /// @dev The SINGLE maker groups of one hybrid match, settled together in one ctfExchange.matchOrders call
    struct SingleBatch {
        OrderIntent[] makerOrders;
        uint256[] makerFillAmounts;
        uint256[] makerFeeAmounts;
        uint256 takerFillAmount;
        uint256 takerFeeAmount;
        uint256 count;
    }

    function hybridMatchOrders(
        bytes32 marketId,
        OrderIntent calldata takerOrder, 
        ICrossMatchingAdapter.MakerOrder[] calldata makerOrders, 
        uint256[] calldata takerFillAmounts,
        uint256[] calldata takerFeeAmounts,
        uint8 singleOrderCount
    ) external onlyOperator notPaused nonReentrant {
        if (makerOrders.length != takerFillAmounts.length) {
            revert MakerFillLengthMismatch();
        }
        if (makerOrders.length != takerFeeAmounts.length) revert ITradingEE.MismatchedArrayLengths();

        SingleBatch memory single;
        if (singleOrderCount > 0) {
            single.makerOrders = new OrderIntent[](singleOrderCount);
            single.makerFillAmounts = new uint256[](singleOrderCount);
            single.makerFeeAmounts = new uint256[](singleOrderCount);
        }
        bool isLong = takerOrder.order.intent == Intent.LONG;

        for (uint256 i = 0; i < makerOrders.length;) {
            ICrossMatchingAdapter.MakerOrder calldata makerOrder = makerOrders[i];
            // One fill and one fee per order: extra entries must not be silently ignored
            if (
                makerOrder.makerFillAmounts.length != makerOrder.orders.length
                    || makerOrder.makerFeeAmounts.length != makerOrder.orders.length
            ) {
                revert ITradingEE.MismatchedArrayLengths();
            }
            if (makerOrder.orderType == ICrossMatchingAdapter.OrderType.SINGLE) {
                if (makerOrder.orders.length != 1 || makerOrder.makerFillAmounts.length != 1) {
                    revert InvalidSingleOrderShape();
                }
                // Collect single maker orders for batch processing
                single.makerOrders[single.count] = makerOrder.orders[0];
                single.makerFillAmounts[single.count] = makerOrder.makerFillAmounts[0];
                single.makerFeeAmounts[single.count] = makerOrder.makerFeeAmounts[0];

                single.takerFillAmount += takerFillAmounts[i];
                single.takerFeeAmount += takerFeeAmounts[i];

                single.count++;
            } else if (isLong) {
                crossMatchLongOrders(marketId, takerOrder, makerOrder, takerFillAmounts[i], takerFeeAmounts[i]);
            } else {
                crossMatchShortOrders(marketId, takerOrder, makerOrder, takerFillAmounts[i], takerFeeAmounts[i]);
            }
            unchecked {
                ++i;
            }
        }
        
        if (single.count != singleOrderCount) {
            revert SingleOrderCountMismatch();
        }

        // Process all single maker orders in a single batch call; the exchange charges their fees
        if (singleOrderCount > 0) {
            ctfExchange.matchOrders(
                takerOrder,
                single.makerOrders,
                single.takerFillAmount,
                single.makerFillAmounts,
                single.takerFeeAmount,
                single.makerFeeAmounts
            );
        }
    }

    function crossMatchShortOrders(
        bytes32 marketId,
        OrderIntent calldata takerOrder,
        ICrossMatchingAdapter.MakerOrder calldata makerGroup,
        uint256 takerFillAmount,
        uint256 takerFeeAmount
    ) internal allUnresolvedQuestionsPresent(marketId, takerOrder, makerGroup.orders) {
        (uint256 fillAmount, Parsed[] memory parsedOrders) = _parseTakerOrderShort(takerOrder, makerGroup, takerFillAmount, takerFeeAmount);
        
        (uint256 totalSellUSDC, uint256 totalCombinedPrice) = _parseMakerOrdersShort(makerGroup, parsedOrders, fillAmount);
        
        // The total combined price must be less than or equal to one
        if (totalCombinedPrice > ONE) {
            revert InvalidCombinedPrice();
        }
        if (takerOrder.side == Side.BUY) _recordTakerBuy(takerOrder, parsedOrders, fillAmount, takerFillAmount, false);
        _validateTakerFee(parsedOrders, fillAmount, false);

        // Execute cross-matching logic (fees are paid in USDC during execution)
        _executeShortCrossMatch(parsedOrders, marketId, totalSellUSDC, fillAmount);

        // Refund any leftover tokens pulled from the taker to the taker order
        _refundLeftoverTokens(takerOrder);
    }

    function _parseTakerOrderShort(
        OrderIntent calldata takerOrder,
        ICrossMatchingAdapter.MakerOrder calldata makerGroup,
        uint256 takerFillAmount,
        uint256 takerFeeAmount
    ) internal returns (uint256 fillAmount, Parsed[] memory parsedOrders) {
        uint256 makingAmount;
        uint256 takingAmount;
        bytes32 orderHash;
        if (takerOrder.side == Side.BUY) {
            // A BUY taker gets every share the makers trade. It is validated, recorded and charged on what the set
            // costs it once the makers are parsed (_recordTakerBuy).
            fillAmount = _makerShares(makerGroup);
            takingAmount = fillAmount;
        } else {
            // A SELL taker: validate its order and record what it sends, as before
            (takingAmount, orderHash) = ctfExchange.performOrderChecks(takerOrder, takerFillAmount, 0);
            fillAmount = takerFillAmount;
            makingAmount = takerFillAmount;
        }

        if (fillAmount == 0) {
            revert InvalidFillAmount();
        }

        parsedOrders = new Parsed[](makerGroup.orders.length + 1);
        parsedOrders[0] = _parseOrder(takerOrder, fillAmount, makingAmount, takingAmount, orderHash);
        parsedOrders[0].feeAmount = takerFeeAmount;
    }

    function _parseMakerOrdersShort(
        ICrossMatchingAdapter.MakerOrder calldata makerGroup,
        Parsed[] memory parsedOrders,
        uint256 fillAmount
    ) internal returns (uint256 totalSellUSDC, uint256 totalCombinedPrice) {
        OrderIntent[] calldata multiOrderMaker = makerGroup.orders;
        uint256[] calldata makerFillAmounts = makerGroup.makerFillAmounts;
        totalCombinedPrice = parsedOrders[0].priceQ6;
        if (parsedOrders[0].side == Side.SELL) {
            totalSellUSDC = parsedOrders[0].counterPayAmount;
        }

        // Validate all maker orders signatures and parameters and update the order status
        for (uint256 i = 0; i < multiOrderMaker.length; ) {
            // A cross group settles every order by the taker's intent: a maker of the other intent would pay or
            // receive the complement of the price it signed
            if (multiOrderMaker[i].order.intent != Intent.SHORT) revert SideNotSupported();
            (uint256 makerTakingAmount, bytes32 orderHash) =
                ctfExchange.performOrderChecks(multiOrderMaker[i], makerFillAmounts[i], makerGroup.makerFeeAmounts[i]);
            _checkMakerShares(multiOrderMaker[i].side, makerTakingAmount, makerFillAmounts[i], fillAmount);

            parsedOrders[i + 1] = _parseOrder(multiOrderMaker[i], fillAmount, makerFillAmounts[i], makerTakingAmount, orderHash);
            parsedOrders[i + 1].feeAmount = makerGroup.makerFeeAmounts[i];
            totalCombinedPrice += parsedOrders[i + 1].priceQ6;
            if (parsedOrders[i + 1].side == Side.SELL) {
                // Flash-mint what merging the seller's shares returns after paying it; burned in full below.
                // fill - payAmount (not counterPayAmount) so rounding never leaves a split short.
                totalSellUSDC += fillAmount - parsedOrders[i + 1].payAmount;
            }
            unchecked {
                ++i;
            }
        }
    }

    function _executeShortCrossMatch(
        Parsed[] memory parsedOrders,
        bytes32 marketId,
        uint256 totalSellUSDC,
        uint256 fillAmount
    ) internal {
        // Collect all funds upfront: USDC from buyers and YES tokens from sellers
        _collectAllFunds(parsedOrders, fillAmount, true);

        // TotalBuyUSDC + TotalSellUSDC = (length of parsedOrders - 1) * fillAmount
        // Add the fillAmount to this amount to get the total WCOL that we need to complete the split
        wcol.mint(fillAmount + totalSellUSDC);

        Parsed memory takerOrder = parsedOrders[0];

        {
            for (uint256 i = 0; i < parsedOrders.length; ) {
                Parsed memory order = parsedOrders[i];
                bytes32 conditionId = neg.getConditionId(order.questionId);
                _splitPosition(conditionId, fillAmount);
                (uint256 makerAssetId, uint256 takerAssetId) = _deriveAssetIds(order);

                if (i != 0) { // only process maker orders
                    if (order.side == Side.BUY) {
                        _distributeNoTokens(order, fillAmount);
                        emit OrderFilled(order.orderHash, order.maker, takerOrder.maker, makerAssetId, takerAssetId, order.makingAmount, order.takingAmount, order.feeAmount);
                    } else {
                        _mergeNoTokens(order, fillAmount);
                        emit OrderFilled(order.orderHash, order.maker, takerOrder.maker, makerAssetId, takerAssetId, order.makingAmount, order.takingAmount, order.feeAmount);
                    }
                }

                unchecked {
                    ++i;
                }
            }
        }

        _processTakerOrderShort(parsedOrders, fillAmount, marketId, totalSellUSDC);
    }

    function _processTakerOrderShort(
        Parsed[] memory parsedOrders,
        uint256 fillAmount,
        bytes32 marketId,
        uint256 totalSellUSDC
    ) internal {
        Parsed memory takerOrder = parsedOrders[0];
        (uint256 makerAssetId, uint256 takerAssetId) = _deriveAssetIds(takerOrder);
        
        if (takerOrder.side == Side.BUY) {
            uint256 takingAmount = _updateTakingWithSurplus(takerOrder.takingAmount, takerOrder.tokenId, 0);
            _distributeNoTokens(parsedOrders[0], fillAmount);
            emit OrderFilled(takerOrder.orderHash, takerOrder.maker, address(this), makerAssetId, takerAssetId, takerOrder.makingAmount, takerOrder.takingAmount, takerOrder.feeAmount);
        } else {
            // Merge NO tokens with taker's YES tokens to get WCOL
            bytes32 conditionId = neg.getConditionId(takerOrder.questionId);
            _mergePositions(conditionId, fillAmount);
            
            // Get actual payout: WCOL balance minus totalSellUSDC
            // (we burn fillAmount + totalSellUSDC, but mergeAllYesTokens adds back fillAmount)
            uint256 takingAmount = _updateTakingWithSurplus(takerOrder.payAmount, 0, totalSellUSDC);
            _payProceeds(takerOrder.maker, takingAmount, takerOrder.feeAmount);
            
            emit OrderFilled(takerOrder.orderHash, takerOrder.maker, address(this), makerAssetId, takerAssetId, takerOrder.makingAmount, takingAmount, takerOrder.feeAmount);
        }

        // Merge all the YES tokens to get USDC
        uint8 pivotIndex = NegRiskIdLib.getQuestionIndex(takerOrder.questionId);
        revNeg.mergeAllYesTokens(marketId, fillAmount, pivotIndex);
        // wrap the generated USDC to the adapter
        wcol.wrap(address(this), fillAmount);

        // burn the WCOL, since we minted it earlier
        wcol.burn(fillAmount + totalSellUSDC);

        emit OrdersMatched(takerOrder.orderHash, takerOrder.maker, makerAssetId, takerAssetId, takerOrder.makingAmount, takerOrder.takingAmount);
    }

    function _distributeNoTokens(
        Parsed memory order,
        uint256 fillAmount
    ) internal {
        // Every share bought goes to the buyer; its fee was paid in USDC with its cash
        ctf.safeTransferFrom(address(this), order.maker, order.tokenId, fillAmount, "");
    }

    function _mergeNoTokens(
        Parsed memory order,
        uint256 fillAmount
    ) internal {
        // Merge NO tokens with user's YES tokens to get WCOL for the sellers
        // The NO tokens are already in the adapter from the split operation
        // ctf.mergePositions with WCOL as collateral returns WCOL to the adapter
        bytes32 conditionId = neg.getConditionId(order.questionId);
        _mergePositions(conditionId, fillAmount);
        
        // Pay the seller its proceeds less its fee, and the fee to the fee receiver
        _payProceeds(order.maker, order.payAmount, order.feeAmount);
    }

    function crossMatchLongOrders(
        bytes32 marketId,
        OrderIntent calldata takerOrder,
        ICrossMatchingAdapter.MakerOrder calldata makerGroup,
        uint256 takerFillAmount,
        uint256 takerFeeAmount
    ) internal allUnresolvedQuestionsPresent(marketId, takerOrder, makerGroup.orders) {
        // Cross-matching function that handles scenarios including resolved questions:
        // 
        // Scenario 1: All buy orders (e.g., 4 users buying Yes1, Yes2, Yes3, Yes4)
        // - Collect USDC from all buyers
        // - Mint WCOL for the total USDC
        // - Split to get YES1 + NO1
        // - Convert NO1 to YES2 + YES3 + YES4
        // - Distribute all YES tokens to respective buyers
        //
        // Scenario 2: Mixed buy/sell orders (e.g., users buying Yes1/Yes3, selling No2/No4)
        // - Collect USDC from buyers
        // - Collect NO tokens from sellers
        // - Mint WCOL for USDC from buyers
        // - Split to get YES1 + NO1
        // - Convert NO1 to YES2 + YES3 + YES4
        // - Distribute YES tokens to buyers
        // - Merge YES tokens with NO tokens from sellers to get USDC
        // - Return USDC to sellers
        // - Burn remaining WCOL to maintain self-financing
        //
        // Scenario 3: Some questions resolved (e.g., Arsenal resolved, users trading on Barcelona, Chelsea, Spurs)
        // - Only process orders for active (unresolved) questions
        // - Use taker's question ID as pivot instead of hardcoded 0
        // - Handle USDC flow correctly for partial market scenarios
        
        (uint256 fillAmount, Parsed[] memory parsedOrders) = _parseTakerOrderLong(takerOrder, makerGroup, takerFillAmount, takerFeeAmount);
        
        uint256 totalSellUSDC = _parseMakerOrdersLong(makerGroup, parsedOrders, fillAmount);
        if (takerOrder.side == Side.BUY) _recordTakerBuy(takerOrder, parsedOrders, fillAmount, takerFillAmount, true);
        _validateTakerFee(parsedOrders, fillAmount, true);
        
        // Execute cross-matching logic
        _executeLongCrossMatch(parsedOrders, marketId, totalSellUSDC, fillAmount);

        // Refund any leftover tokens pulled from the taker to the taker order
        _refundLeftoverTokens(takerOrder);
    }

    function _parseTakerOrderLong(
        OrderIntent calldata takerOrder,
        ICrossMatchingAdapter.MakerOrder calldata makerGroup,
        uint256 takerFillAmount,
        uint256 takerFeeAmount
    ) internal returns (uint256 fillAmount, Parsed[] memory parsedOrders) {
        uint256 makingAmount;
        uint256 takingAmount;
        bytes32 orderHash;
        if (takerOrder.side == Side.BUY) {
            // A BUY taker gets every share the makers trade. It is validated, recorded and charged on what the set
            // costs it once the makers are parsed (_recordTakerBuy).
            fillAmount = _makerShares(makerGroup);
            takingAmount = fillAmount;
        } else {
            // A SELL taker: validate its order and record what it sends, as before
            (takingAmount, orderHash) = ctfExchange.performOrderChecks(takerOrder, takerFillAmount, 0);
            fillAmount = takerFillAmount;
            makingAmount = takerFillAmount;
        }

        if (fillAmount == 0) {
            revert InvalidFillAmount();
        }

        parsedOrders = new Parsed[](makerGroup.orders.length + 1);

        // Store parsed taker order; maker orders are validated in the aggregation loop below
        parsedOrders[0] = _parseOrder(takerOrder, fillAmount, makingAmount, takingAmount, orderHash);
        parsedOrders[0].feeAmount = takerFeeAmount;
    }

    function _parseMakerOrdersLong(
        ICrossMatchingAdapter.MakerOrder calldata makerGroup,
        Parsed[] memory parsedOrders,
        uint256 fillAmount
    ) internal returns (uint256 totalSellUSDC) {
        OrderIntent[] calldata multiOrderMaker = makerGroup.orders;
        uint256[] calldata makerFillAmounts = makerGroup.makerFillAmounts;
        uint256 totalCombinedPrice = 0;
        
        // Note: We can have:
        // 1. All buy orders: 4 users buying different YES tokens (Yes1, Yes2, Yes3, Yes4)
        // 2. All sell orders: users selling NO tokens (e.g., No Barca, No Arsenal, No Chelsea)
        // 3. Mixed buy/sell orders: some users buying YES, some selling NO
        
        // Parse taker order
        if (parsedOrders[0].side == Side.SELL) {
            totalSellUSDC = parsedOrders[0].payAmount;
        }
        totalCombinedPrice = parsedOrders[0].priceQ6;
        
        // Parse maker orders
        for (uint256 i = 0; i < multiOrderMaker.length; ) {
            // A cross group settles every order by the taker's intent: a maker of the other intent would pay or
            // receive the complement of the price it signed
            if (multiOrderMaker[i].order.intent != Intent.LONG) revert SideNotSupported();
            (uint256 makerTakingAmount, bytes32 orderHash) =
                ctfExchange.performOrderChecks(multiOrderMaker[i], makerFillAmounts[i], makerGroup.makerFeeAmounts[i]);
            _checkMakerShares(multiOrderMaker[i].side, makerTakingAmount, makerFillAmounts[i], fillAmount);

            parsedOrders[i + 1] = _parseOrder(multiOrderMaker[i], fillAmount, makerFillAmounts[i], makerTakingAmount, orderHash);
            parsedOrders[i + 1].feeAmount = makerGroup.makerFeeAmounts[i];
            if (parsedOrders[i + 1].side == Side.SELL) {
                // Flash-mint what merging the seller's shares returns after paying it; burned in full below.
                // fill - counterPayAmount (not payAmount) so rounding never leaves the split short.
                totalSellUSDC += fillAmount - parsedOrders[i + 1].counterPayAmount;
            }
            totalCombinedPrice += parsedOrders[i + 1].priceQ6;
            unchecked {
                ++i;
            }
        }
        
        // Validate that the combined price of all orders equals or exceeds 1
        if (totalCombinedPrice < ONE) {
            revert InvalidCombinedPrice();
        }
    }
    
    function _executeLongCrossMatch(
        Parsed[] memory parsedOrders,
        bytes32 marketId,
        uint256 totalSellUSDC,
        uint256 fillAmount
    ) internal {
        // Collect all funds upfront: USDC from buyers and NO tokens from sellers
        _collectAllFunds(parsedOrders, fillAmount, false);

        
        if (totalSellUSDC > 0) {
            // mint wcol here
            wcol.mint(totalSellUSDC);
        }

        uint8 pivotId = NegRiskIdLib.getQuestionIndex(parsedOrders[0].questionId);
        bytes32 pivotConditionId = neg.getConditionId(parsedOrders[0].questionId);
        _splitAllYesTokens(pivotConditionId, pivotId, fillAmount, marketId);
        
        // STEP 3: Distribute YES tokens to buyers
        _handleBuyOrders(parsedOrders, fillAmount);
        
        // STEP 4: Handle sell orders: return USDC to sellers
        _handleSellOrders(parsedOrders, fillAmount);

        Parsed memory takerOrder = parsedOrders[0];
        (uint256 makerAssetId, uint256 takerAssetId) = _deriveAssetIds(takerOrder);
        
        if (takerOrder.side == Side.BUY) {
            uint256 takingAmount = _updateTakingWithSurplus(takerOrder.takingAmount, takerOrder.tokenId, 0);
            _processBuyOrder(takerOrder, fillAmount);
            emit OrderFilled(takerOrder.orderHash, takerOrder.maker, address(this), makerAssetId, takerAssetId, takerOrder.makingAmount, takerOrder.takingAmount, takerOrder.feeAmount);
        } else {
            // Merge taker's NO tokens with YES to get WCOL
            bytes32 conditionId = neg.getConditionId(takerOrder.questionId);
            _mergePositions(conditionId, fillAmount);
            
            // Get actual payout: WCOL balance minus totalSellUSDC (which will be burned)
            uint256 takingAmount = _updateTakingWithSurplus(takerOrder.counterPayAmount, 0, totalSellUSDC);
            _payProceeds(takerOrder.maker, takingAmount, takerOrder.feeAmount);
            
            emit OrderFilled(takerOrder.orderHash, takerOrder.maker, address(this), makerAssetId, takerAssetId, takerOrder.makingAmount, takingAmount, takerOrder.feeAmount);
        }

        // STEP 5: Burning extra WCOL to maintain self-financing
        // We minted totalSellUSDC upfront, now burn it back
        if (totalSellUSDC > 0) {
            wcol.burn(totalSellUSDC);
        }

        emit OrdersMatched(takerOrder.orderHash, takerOrder.maker, makerAssetId, takerAssetId, takerOrder.makingAmount, takerOrder.takingAmount);
    }

    function _splitAllYesTokens(
        bytes32 pivotConditionId,
        uint8 pivotId,
        uint256 fillAmount,
        bytes32 marketId
    ) internal {
        _splitPosition(pivotConditionId, fillAmount);
        uint256 indexSet = 1 << pivotId;
        neg.convertPositions(marketId, indexSet, fillAmount);
    }
    
    function _handleSellOrders(
        Parsed[] memory parsedOrders,
        uint256 fillAmount
    ) internal {
        Parsed memory takerOrder = parsedOrders[0];
        for (uint256 i = 1; i < parsedOrders.length; i++) {
            if (parsedOrders[i].side == Side.SELL) {
                _processSellOrder(parsedOrders[i], fillAmount);
                (uint256 makerAssetId, uint256 takerAssetId) = _deriveAssetIds(parsedOrders[i]);
                emit OrderFilled(parsedOrders[i].orderHash, parsedOrders[i].maker, takerOrder.maker, makerAssetId, takerAssetId, parsedOrders[i].makingAmount, parsedOrders[i].takingAmount, parsedOrders[i].feeAmount);
            }
        }
    }
    
    function _processSellOrder(
        Parsed memory order,
        uint256 fillAmount
    ) internal {
        // For sell orders, we need to merge the user's NO tokens with the generated YES tokens
        // to get WCOL, which pays the seller's proceeds and its fee
        
        if (order.side != Side.SELL) revert OrderNotSell();
        
        // Get the condition ID for this question from the NegRiskAdapter
        bytes32 conditionId = neg.getConditionId(order.questionId);
        
        // Merge positions to get WCOL
        _mergePositions(conditionId, fillAmount);
        
        // Pay the seller its proceeds less its fee, and the fee to the fee receiver
        _payProceeds(order.maker, order.counterPayAmount, order.feeAmount);
    }

    function _handleBuyOrders(
        Parsed[] memory parsedOrders,
        uint256 fillAmount
    ) internal {
        Parsed memory takerOrder = parsedOrders[0];
        for (uint256 i = 1; i < parsedOrders.length; i++) {
            if (parsedOrders[i].side == Side.BUY) {
                _processBuyOrder(parsedOrders[i], fillAmount);
                (uint256 makerAssetId, uint256 takerAssetId) = _deriveAssetIds(parsedOrders[i]);
                emit OrderFilled(parsedOrders[i].orderHash, parsedOrders[i].maker, takerOrder.maker, makerAssetId, takerAssetId, parsedOrders[i].makingAmount, parsedOrders[i].takingAmount, parsedOrders[i].feeAmount);
            }
        }
    }
    
    function _processBuyOrder(
        Parsed memory order,
        uint256 fillAmount
    ) internal {
        if (order.side == Side.BUY) {
            
            // Get the YES token position ID for this specific question
            uint256 yesPositionId = order.tokenId;
            
            // Every share bought goes to the buyer; its fee was paid in USDC with its cash
            ctf.safeTransferFrom(
                address(this),
                order.maker,
                yesPositionId,
                fillAmount,
                ""
            );

            // No YES tokens are left in the adapter
        }
    }
    
    /// @dev internal function to collect all funds from users: USDC from buyers and tokens from sellers
    function _collectAllFunds(Parsed[] memory parsedOrders, uint256 fillAmount, bool isShort) internal {
        for (uint256 i = 0; i < parsedOrders.length; i++) {
            if (parsedOrders[i].side == Side.BUY) {
                // For buy orders, we need to collect USDC from the buyer
                uint256 usdcAmount = isShort ? parsedOrders[i].counterPayAmount : parsedOrders[i].payAmount;
                uint256 feeAmount = parsedOrders[i].feeAmount;

                // Transfer USDC and the buyer's fee from buyer to this contract
                usdc.transferFrom(parsedOrders[i].maker, address(this), usdcAmount + feeAmount);
                // wrap the USDC to WCOL; the fee is paid out in USDC and never wrapped
                wcol.wrap(address(this), usdcAmount);
                _chargeFee(feeAmount, false);
            } else {
                // For sell orders, collect tokens from the seller
                // LONG SELL = NO tokens, SHORT SELL = YES tokens
                ctf.safeTransferFrom(
                    parsedOrders[i].maker,
                    address(this),
                    parsedOrders[i].tokenId,
                    fillAmount,
                    ""
                );
            }
        }
    }
    
    function _parseOrder(
        OrderIntent calldata order,
        uint256 fillAmount,
        uint256 makingAmount,
        uint256 takingAmount,
        bytes32 orderHash
    ) internal view returns (Parsed memory) {
        uint256 priceQ6 = order.order.price;
        uint256 payUSDC = (priceQ6 * fillAmount) / ONE;
        // the usdc amount that we need to return to the seller
        uint256 usdcToReturn = (ONE - priceQ6) * fillAmount / ONE;

        // token side
        bool isYes = true;
        if (order.order.intent == Intent.LONG) {
            if (order.side == Side.BUY) {
                isYes = true;
            } else {
                isYes = false;
            }
        } else {
            if (order.side == Side.SELL) {
                isYes = true;
            } else {
                isYes = false;
            }
        }
        uint256 positionId = neg.getPositionId(order.order.questionId, isYes);
        if (positionId != order.tokenId) revert QuestionIdMismatch();

        return Parsed({
            maker: order.order.maker,
            side: order.side,
            tokenId: order.tokenId,
            priceQ6: priceQ6,
            payAmount: payUSDC,
            counterPayAmount: usdcToReturn,
            questionId: order.order.questionId,
            feeAmount: 0, // set by the caller from the operator's fee arrays
            makingAmount: makingAmount,
            takingAmount: takingAmount,
            orderHash: orderHash
        });
    }

    /// @dev Caps the taker's fee like the exchange does: on min(cash, shares - cash), where the cash is what the taker
    /// actually spends (BUY) or receives (SELL), not what it signed for. That cash is whatever the makers do not cover:
    /// - LONG: the makers put in C = sum of BUY payAmount + sum of SELL (fill - counterPayAmount).
    ///   A BUY taker spends fill - C, pulled exactly (_recordTakerBuy); a SELL taker receives C.
    ///   If C covers the whole set, a BUY taker pays its signed price and gets the surplus back: its cap is 0.
    /// - SHORT: the makers put in D = sum of BUY (fill - counterPayAmount) + sum of SELL payAmount.
    ///   A BUY taker spends D; a SELL taker receives fill - D.
    function _validateTakerFee(Parsed[] memory parsedOrders, uint256 fillAmount, bool isLong) internal view {
        // A zero fee always passes the cap
        if (parsedOrders[0].feeAmount == 0) return;

        uint256 makersIn = _makersIn(parsedOrders, fillAmount, isLong);

        // A LONG SELL or SHORT BUY taker gets the makers' side; a LONG BUY or SHORT SELL taker the remainder.
        // A SELL taker's fee is also checked against its actual proceeds at payout.
        uint256 cashValue;
        if ((parsedOrders[0].side == Side.SELL) == isLong) cashValue = makersIn;
        else if (makersIn < fillAmount) cashValue = fillAmount - makersIn;
        // Cap on min(cash, shares - cash) with fillAmount the shares, so a taker and its complement are capped the
        // same, matching the exchange. cashValue can exceed fillAmount only when the combined price runs above 1
        // (the taker trades above par); clamp the complement to 0 there, which caps that degenerate case at 0.
        uint256 complement = fillAmount > cashValue ? fillAmount - cashValue : 0;
        ctfExchange.validateFee(parsedOrders[0].feeAmount, complement < cashValue ? complement : cashValue);
    }

    /// @dev What the makers put into the set (see _validateTakerFee): LONG C, SHORT D
    function _makersIn(Parsed[] memory parsedOrders, uint256 fillAmount, bool isLong)
        internal
        pure
        returns (uint256 makersIn)
    {
        for (uint256 i = 1; i < parsedOrders.length; i++) {
            Parsed memory order = parsedOrders[i];
            makersIn += (order.side == Side.BUY) == isLong ? order.payAmount : fillAmount - order.counterPayAmount;
        }
    }

    /// @dev The shares every order of a cross group trades, set by its first maker: a SELL maker's fill, or what a BUY
    /// maker's cash buys at its price. _checkMakerShares holds every maker to it.
    function _makerShares(ICrossMatchingAdapter.MakerOrder calldata makerGroup) internal pure returns (uint256) {
        if (makerGroup.orders.length == 0) revert InvalidFillAmount();
        OrderIntent calldata maker = makerGroup.orders[0];
        uint256 fill = makerGroup.makerFillAmounts[0];
        if (maker.side == Side.SELL) return fill;
        return CalculatorHelper.calculateTakingAmount(fill, maker.makerAmount, maker.takerAmount);
    }

    /// @dev Validates and records a BUY taker of a cross group on what the set actually costs it, and sets it to be
    /// pulled exactly that: what the makers do not cover (LONG fill - makersIn, SHORT makersIn). If the makers alone
    /// pay for a LONG set, the taker pays its signed price for the shares and gets the surplus back, as before.
    function _recordTakerBuy(
        OrderIntent calldata takerOrder,
        Parsed[] memory parsedOrders,
        uint256 fillAmount,
        uint256 takerFillAmount,
        bool isLong
    ) internal {
        uint256 makersIn = _makersIn(parsedOrders, fillAmount, isLong);
        uint256 cost;
        if (!isLong) cost = makersIn;
        else if (makersIn < fillAmount) cost = fillAmount - makersIn;
        else cost = parsedOrders[0].payAmount;

        // Never more than the operator sent for this group
        if (cost > takerFillAmount) revert ITradingEE.AssetAccountingMismatch();
        // Validates the taker and records the cost on its order; a zero cost reverts ZeroMakerAmount
        (uint256 takingAmount, bytes32 orderHash) = ctfExchange.performOrderChecks(takerOrder, cost, 0);
        // The shares it gets must be at least what the cost buys at its worst price
        if (takingAmount > fillAmount) revert ITradingEE.TooLittleTokensReceived();

        parsedOrders[0].makingAmount = cost;
        parsedOrders[0].orderHash = orderHash;
        if (isLong) parsedOrders[0].payAmount = cost;
        else parsedOrders[0].counterPayAmount = cost;
    }

    /// @dev Pays a seller its proceeds less its fee, and the fee to the fee receiver, both in USDC
    function _payProceeds(address seller, uint256 proceeds, uint256 feeAmount) internal {
        if (feeAmount > proceeds) revert ITradingEE.FeeExceedsProceeds();
        uint256 amountOut = proceeds - feeAmount;
        if (amountOut > 0) {
            wcol.unwrap(seller, amountOut);
        }
        _chargeFee(feeAmount, true);
    }

    /// @dev Pays a fee to the fee receiver in USDC: a BUY fee from the USDC pulled with the buyer's cash,
    /// a SELL fee by unwrapping WCOL from the seller's proceeds
    function _chargeFee(uint256 feeAmount, bool fromWcol) internal {
        if (feeAmount > 0) {
            if (fromWcol) wcol.unwrap(feeReceiver, feeAmount);
            else usdc.transfer(feeReceiver, feeAmount);
            emit FeeCharged(feeReceiver, feeAmount);
        }
    }
    

    function getCollateral() public view override(IAssets, ICrossMatchingAdapter) returns (address) {
        return address(wcol);
    }

    function getCtf() public view override(IAssets, ICrossMatchingAdapter) returns (address) {
        return address(ctf);
    }

    /// @notice Returns the address that receives every fee the adapter collects
    function getFeeReceiver() external view returns (address) {
        return feeReceiver;
    }

    /// @notice Sets the address that receives every fee the adapter collects
    /// @param receiver - The new fee receiver, never the zero address
    function setFeeReceiver(address receiver) external onlyAdmin {
        _setFeeReceiver(receiver);
    }

    /// @notice Stops cross-matching on this adapter: every hybridMatchOrders call reverts with Paused until it is
    /// unpaused. Each exchange keeps its own pause for matches sent to it directly
    function pauseTrading() external onlyAdmin {
        _pauseTrading();
    }

    /// @notice Resumes cross-matching on this adapter
    function unpauseTrading() external onlyAdmin {
        _unpauseTrading();
    }

    function _setFeeReceiver(address receiver) internal {
        if (receiver == address(0)) revert InvalidFeeReceiver();
        feeReceiver = receiver;
        emit FeeReceiverUpdated(receiver);
    }

    function _refundLeftoverTokens(
        OrderIntent calldata takerOrder
    ) internal {
        uint256 makerAssetId;
        if (takerOrder.side == Side.BUY){
            makerAssetId = 0;
        } else {
            makerAssetId = takerOrder.tokenId;
        }

        uint256 refund = _getBalance(makerAssetId);
        if (makerAssetId == 0) {
            if (refund > 0) wcol.unwrap(takerOrder.order.maker, refund);
        } else {
            if (refund > 0) _transfer(address(this), takerOrder.order.maker, makerAssetId, refund);
        }

        // A match never leaves USDC behind, so any found here was sent by mistake: the fee receiver can return it
        uint256 usdcLeft = usdc.balanceOf(address(this));
        if (usdcLeft > 0) usdc.transfer(feeReceiver, usdcLeft);
    }

    function _mergePositions(bytes32 _conditionId, uint256 _amount) internal {
        ctf.mergePositions(address(wcol), bytes32(0), _conditionId, Helpers.partition(), _amount);
    }

    /// @dev internal function to avoid stack too deep in convertPositions
    function _splitPosition(bytes32 _conditionId, uint256 _amount) internal {
        ctf.splitPosition(address(wcol), bytes32(0), _conditionId, Helpers.partition(), _amount);
    }

    function _updateTakingWithSurplus(uint256 minimumAmount, uint256 tokenId, uint256 burnAmount) internal returns (uint256) {
        uint256 actualAmount = _getBalance(tokenId);
        if (actualAmount < burnAmount + minimumAmount) revert ITradingEE.TooLittleTokensReceived();
        return actualAmount - burnAmount;
    }

    function _deriveAssetIds(Parsed memory order) internal pure returns (uint256 makerAssetId, uint256 takerAssetId) {
        if (order.side == Side.BUY) return (0, order.tokenId);
        return (order.tokenId, 0);
    }

    /// @dev Ensures the maker leg settles exactly `fillAmount` shares so that the order book
    ///      accounting (driven by makerFillAmounts) cannot diverge from the on-chain
    ///      settlement (driven by fillAmount).
    function _checkMakerShares(
        Side makerSide,
        uint256 makerTakingAmount,
        uint256 makerFillAmount,
        uint256 fillAmount
    ) internal pure {
        uint256 makerShares = makerSide == Side.BUY ? makerTakingAmount : makerFillAmount;
        if (makerShares != fillAmount) revert FillAmountMismatch();
    }
}

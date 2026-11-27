// SPDX-License-Identifier: MIT
pragma solidity 0.8.19;

import {Test} from "forge-std/Test.sol";
import {CrossMatchingAdapter} from "src/CrossMatchingAdapter.sol";
import {ICrossMatchingAdapter} from "src/interfaces/ICrossMatchingAdapter.sol";
import {NegRiskAdapter} from "src/NegRiskAdapter.sol";
import {NegRiskOperator} from "src/NegRiskOperator.sol";
import {RevNegRiskAdapter} from "src/RevNegRiskAdapter.sol";
import {IRevNegRiskAdapter} from "src/interfaces/IRevNegRiskAdapter.sol";
import {IConditionalTokens} from "src/interfaces/IConditionalTokens.sol";
import {INegRiskAdapter} from "src/interfaces/INegRiskAdapter.sol";
import {ICTFExchange} from "src/interfaces/ICTFExchange.sol";
import {IERC20} from "openzeppelin-contracts/token/ERC20/IERC20.sol";
import {CTFExchange} from "lib/ctf-exchange/src/exchange/CTFExchange.sol";
import {Side, SignatureType, Order, Intent, OrderIntent} from "lib/ctf-exchange/src/exchange/libraries/OrderStructs.sol";
import {Deployer} from "lib/ctf-exchange/src/dev/util/Deployer.sol";
import {TestHelper} from "lib/ctf-exchange/src/dev/TestHelper.sol";
import {WrappedCollateral} from "src/WrappedCollateral.sol";
import {MockUSDC, MockVault} from "src/test/CrossMatchingAdapterHybridCrossOrders.t.sol";

/// @notice Shared setup for CrossMatchingAdapter tests: the same deployment as
/// CrossMatchingAdapterHybridCrossOrders.t.sol, plus ready-made 3-question cross-matches.
abstract contract CrossMatchingAdapterTestBase is Test, TestHelper {
    /// @dev One cross-match: the arguments for hybridMatchOrders
    struct CrossMatch {
        OrderIntent taker;
        ICrossMatchingAdapter.MakerOrder[] makers;
        uint256[] takerFillAmounts;
        uint256[] takerFeeAmounts;
    }

    /// @dev One order of a generated cross-match (see _participant)
    struct Leg {
        uint256 user;
        bytes32 q;
        bool isLong;
        bool buys;
        uint256 yesPrice;
        uint256 fill;
    }

    CrossMatchingAdapter public adapter;
    NegRiskAdapter public negRiskAdapter;
    NegRiskOperator public negRiskOperator;
    RevNegRiskAdapter public revNegRiskAdapter;
    CTFExchange public ctfExchange;
    IConditionalTokens public ctf;
    IERC20 public usdc;
    WrappedCollateral public wcol;
    address public vault;
    address public oracle;
    address public feeReceiver;

    address public user1;
    address public user2;
    address public user3;
    uint256 internal _user1PK = 0x1111;
    uint256 internal _user2PK = 0x2222;
    uint256 internal _user3PK = 0x3333;

    bytes32 public marketId;
    bytes32 public questionId;
    uint256 public yesPositionId;
    uint256 public noPositionId;

    function setUp() public virtual {
        oracle = vm.createWallet("oracle").addr;
        feeReceiver = makeAddr("feeReceiver");
        usdc = IERC20(address(new MockUSDC()));
        ctf = IConditionalTokens(Deployer.ConditionalTokens());
        vault = address(new MockVault());

        negRiskAdapter = new NegRiskAdapter(address(ctf), address(usdc), vault);
        negRiskOperator = new NegRiskOperator(address(negRiskAdapter));
        negRiskOperator.setOracle(address(oracle));
        wcol = WrappedCollateral(address(negRiskAdapter.wcol()));

        ctfExchange = new CTFExchange(address(usdc), address(negRiskAdapter), address(0), address(0), feeReceiver);
        revNegRiskAdapter =
            new RevNegRiskAdapter(address(ctf), address(usdc), vault, INegRiskAdapter(address(negRiskAdapter)));
        negRiskAdapter.addAdmin(address(ctfExchange));
        // creating markets takes the market creator role: tokens on the exchange, setPrepared on the adapter
        ctfExchange.addMarketCreator(address(this));
        negRiskAdapter.addMarketCreator(address(this));
        negRiskOperator.addMarketCreator(address(this));

        vm.startPrank(address(ctfExchange));
        ctf.setApprovalForAll(address(negRiskAdapter), true);
        ctf.setApprovalForAll(address(ctfExchange), true);
        vm.stopPrank();

        adapter = new CrossMatchingAdapter(
            negRiskOperator,
            ICTFExchange(address(ctfExchange)),
            IRevNegRiskAdapter(address(revNegRiskAdapter)),
            feeReceiver
        );

        vm.startPrank(address(negRiskAdapter));
        ctf.setApprovalForAll(address(ctfExchange), true);
        wcol.addOwner(address(revNegRiskAdapter));
        vm.stopPrank();

        user1 = vm.addr(_user1PK);
        user2 = vm.addr(_user2PK);
        user3 = vm.addr(_user3PK);

        marketId = negRiskOperator.prepareMarket(0, "Test Market");
        questionId = negRiskOperator.prepareQuestion(marketId, "Test Question", 0);
        yesPositionId = negRiskAdapter.getPositionId(questionId, true);
        noPositionId = negRiskAdapter.getPositionId(questionId, false);
        ctfExchange.registerToken(yesPositionId, noPositionId, negRiskAdapter.getConditionId(questionId), questionId);

        _enableAdapter(adapter);
        ctf.setApprovalForAll(address(ctfExchange), true);
    }

    /*//////////////////////////////////////////////////////////////
                        DEPLOYMENT HELPERS
    //////////////////////////////////////////////////////////////*/

    /// @dev Everything an adapter needs to settle: WCOL ownership, exchange operator role, user approvals
    function _enableAdapter(CrossMatchingAdapter a) internal {
        vm.prank(address(negRiskAdapter));
        wcol.addOwner(address(a));
        ctfExchange.addOperator(address(a));
        address[3] memory users = [user1, user2, user3];
        for (uint256 i = 0; i < 3; i++) {
            if (usdc.balanceOf(users[i]) == 0) deal(address(usdc), users[i], 100_000_000e6);
            vm.startPrank(users[i]);
            usdc.approve(address(a), type(uint256).max);
            usdc.approve(address(ctfExchange), type(uint256).max);
            ctf.setApprovalForAll(address(ctfExchange), true);
            ctf.setApprovalForAll(address(a), true);
            // SINGLE groups settle through the exchange, which moves positions via the NegRiskAdapter
            ctf.setApprovalForAll(address(negRiskAdapter), true);
            vm.stopPrank();
        }
    }

    /// @dev USDC sitting in `to` before a match
    function _strayUsdc(address to, uint256 amount) internal {
        MockUSDC(address(usdc)).mint(to, amount);
    }

    /// @dev Fully backed WCOL sitting in `to` before a match
    function _strayWcol(address to, uint256 amount) internal {
        MockUSDC(address(usdc)).mint(address(wcol), amount);
        vm.startPrank(address(negRiskAdapter));
        wcol.mint(amount);
        wcol.transfer(to, amount);
        vm.stopPrank();
    }

    /// @dev Positions minted in tests have no collateral behind them; back them in the CTF so merges can pay out
    function _backCtf(uint256 amount) internal {
        _strayWcol(address(ctf), amount);
    }

    /*//////////////////////////////////////////////////////////////
                        CROSS-MATCH SHAPES (3 questions, 1 share)
    //////////////////////////////////////////////////////////////*/

    /// @dev Adds two questions to the market (three in total) and registers their tokens
    function _threeQuestions()
        internal
        returns (bytes32[3] memory questionIds, uint256[3] memory yesIds, uint256[3] memory noIds)
    {
        questionIds[0] = questionId;
        yesIds[0] = yesPositionId;
        noIds[0] = noPositionId;
        for (uint256 i = 1; i < 3; i++) {
            questionIds[i] =
                negRiskOperator.prepareQuestion(marketId, bytes(abi.encodePacked("Question ", i)), bytes32(i + 1));
            yesIds[i] = negRiskAdapter.getPositionId(questionIds[i], true);
            noIds[i] = negRiskAdapter.getPositionId(questionIds[i], false);
            ctfExchange.registerToken(yesIds[i], noIds[i], negRiskAdapter.getConditionId(questionIds[i]), questionIds[i]);
        }
        negRiskAdapter.setPrepared(marketId);
    }

    /// @dev LONG, taker BUY: user1 buys YES0 at `takerPrice`; user2/user3 buy YES1/YES2 at 0.30.
    /// Prices sum to takerPrice + 0.60; anything above 1.00 is surplus refunded to the taker.
    function _longTakerBuy(uint256 takerPrice) internal returns (CrossMatch memory m) {
        return _longTakerBuyAt(takerPrice, 0.30e6);
    }

    /// @dev LONG, taker BUY: user1 buys YES0 at `takerPrice`; user2/user3 buy YES1/YES2 at `makerPrice` each.
    function _longTakerBuyAt(uint256 takerPrice, uint256 makerPrice) internal returns (CrossMatch memory m) {
        (bytes32[3] memory q, uint256[3] memory yes,) = _threeQuestions();
        m.taker = _createAndSignOrder(user1, yes[0], 0, takerPrice, 1e6, q[0], 0, _user1PK);
        m.makers = new ICrossMatchingAdapter.MakerOrder[](1);
        m.makers[0].orderType = ICrossMatchingAdapter.OrderType.CROSS_MATCH;
        m.makers[0].orders = new OrderIntent[](2);
        m.makers[0].orders[0] = _createAndSignOrder(user2, yes[1], 0, makerPrice, 1e6, q[1], 0, _user2PK);
        m.makers[0].orders[1] = _createAndSignOrder(user3, yes[2], 0, makerPrice, 1e6, q[2], 0, _user3PK);
        m.makers[0].makerFillAmounts = _pair(makerPrice, makerPrice);
        m.takerFillAmounts = _single(takerPrice);
        m.takerFeeAmounts = _single(0);
        m.makers[0].makerFeeAmounts = _pair(0, 0);
    }

    /// @dev LONG, taker SELL: user1 sells NO0 for 0.60; user2/user3 buy YES1/YES2 at 0.30. Exact (sum 1.00).
    function _longTakerSell() internal returns (CrossMatch memory m) {
        (bytes32[3] memory q, uint256[3] memory yes, uint256[3] memory no) = _threeQuestions();
        dealERC1155(address(ctf), user1, no[0], 5e6);
        m.taker = _createAndSignOrder(user1, no[0], 1, 1e6, 0.60e6, q[0], 0, _user1PK);
        m.makers = new ICrossMatchingAdapter.MakerOrder[](1);
        m.makers[0].orderType = ICrossMatchingAdapter.OrderType.CROSS_MATCH;
        m.makers[0].orders = new OrderIntent[](2);
        m.makers[0].orders[0] = _createAndSignOrder(user2, yes[1], 0, 0.30e6, 1e6, q[1], 0, _user2PK);
        m.makers[0].orders[1] = _createAndSignOrder(user3, yes[2], 0, 0.30e6, 1e6, q[2], 0, _user3PK);
        m.makers[0].makerFillAmounts = _pair(0.30e6, 0.30e6);
        m.takerFillAmounts = _single(1e6);
        m.takerFeeAmounts = _single(0);
        m.makers[0].makerFeeAmounts = _pair(0, 0);
    }

    /// @dev SHORT, taker BUY: user1 buys NO0 for 0.60; user2/user3 sell YES1/YES2 at 0.30. Exact (sum 1.00).
    function _shortTakerBuy() internal returns (CrossMatch memory m) {
        (bytes32[3] memory q, uint256[3] memory yes, uint256[3] memory no) = _threeQuestions();
        dealERC1155(address(ctf), user2, yes[1], 5e6);
        dealERC1155(address(ctf), user3, yes[2], 5e6);
        _backCtf(10e6);
        m.taker = _createAndSignOrder(user1, no[0], 0, 0.60e6, 1e6, q[0], 1, _user1PK);
        m.makers = new ICrossMatchingAdapter.MakerOrder[](1);
        m.makers[0].orderType = ICrossMatchingAdapter.OrderType.CROSS_MATCH;
        m.makers[0].orders = new OrderIntent[](2);
        m.makers[0].orders[0] = _createAndSignOrder(user2, yes[1], 1, 1e6, 0.30e6, q[1], 1, _user2PK);
        m.makers[0].orders[1] = _createAndSignOrder(user3, yes[2], 1, 1e6, 0.30e6, q[2], 1, _user3PK);
        m.makers[0].makerFillAmounts = _pair(1e6, 1e6);
        m.takerFillAmounts = _single(0.60e6);
        m.takerFeeAmounts = _single(0);
        m.makers[0].makerFeeAmounts = _pair(0, 0);
    }

    /// @dev SHORT, taker SELL: user1 sells YES0 for 0.30; user2/user3 sell YES1 at 0.30 and YES2 at 0.40. Exact.
    function _shortTakerSell() internal returns (CrossMatch memory m) {
        (bytes32[3] memory q, uint256[3] memory yes,) = _threeQuestions();
        dealERC1155(address(ctf), user1, yes[0], 5e6);
        dealERC1155(address(ctf), user2, yes[1], 5e6);
        dealERC1155(address(ctf), user3, yes[2], 5e6);
        _backCtf(10e6);
        m.taker = _createAndSignOrder(user1, yes[0], 1, 1e6, 0.30e6, q[0], 1, _user1PK);
        m.makers = new ICrossMatchingAdapter.MakerOrder[](1);
        m.makers[0].orderType = ICrossMatchingAdapter.OrderType.CROSS_MATCH;
        m.makers[0].orders = new OrderIntent[](2);
        m.makers[0].orders[0] = _createAndSignOrder(user2, yes[1], 1, 1e6, 0.30e6, q[1], 1, _user2PK);
        m.makers[0].orders[1] = _createAndSignOrder(user3, yes[2], 1, 1e6, 0.40e6, q[2], 1, _user3PK);
        m.makers[0].makerFillAmounts = _pair(1e6, 1e6);
        m.takerFillAmounts = _single(1e6);
        m.takerFeeAmounts = _single(0);
        m.makers[0].makerFeeAmounts = _pair(0, 0);
    }

    /// @dev 0 = LONG taker BUY (exact), 1 = LONG taker SELL, 2 = SHORT taker BUY, 3 = SHORT taker SELL
    function _shape(uint256 kind) internal returns (CrossMatch memory) {
        if (kind == 0) return _longTakerBuy(0.40e6);
        if (kind == 1) return _longTakerSell();
        if (kind == 2) return _shortTakerBuy();
        return _shortTakerSell();
    }

    /// @dev SINGLE group: user1 trades `shares` of YES0 (or NO0) at 0.50 against user2 through the exchange.
    function _singleMatch(bool takerBuys, bool yesToken) internal returns (CrossMatch memory m) {
        uint256 token = yesToken ? yesPositionId : noPositionId;
        // LONG buys YES / sells NO; SHORT sells YES / buys NO
        uint8 takerIntent = (takerBuys == yesToken) ? 0 : 1;
        uint8 makerIntent = 1 - takerIntent;
        if (takerBuys) {
            dealERC1155(address(ctf), user2, token, 5e6);
            m.taker = _createAndSignOrder(user1, token, 0, 0.50e6, 1e6, questionId, takerIntent, _user1PK);
            m.takerFillAmounts = _single(0.50e6);
        } else {
            dealERC1155(address(ctf), user1, token, 5e6);
            m.taker = _createAndSignOrder(user1, token, 1, 1e6, 0.50e6, questionId, takerIntent, _user1PK);
            m.takerFillAmounts = _single(1e6);
        }
        m.makers = new ICrossMatchingAdapter.MakerOrder[](1);
        m.makers[0].orderType = ICrossMatchingAdapter.OrderType.SINGLE;
        m.makers[0].orders = new OrderIntent[](1);
        m.makers[0].orders[0] = takerBuys
            ? _createAndSignOrder(user2, token, 1, 1e6, 0.50e6, questionId, makerIntent, _user2PK)
            : _createAndSignOrder(user2, token, 0, 0.50e6, 1e6, questionId, makerIntent, _user2PK);
        m.makers[0].makerFillAmounts = _single(takerBuys ? 1e6 : 0.50e6);
        m.makers[0].makerFeeAmounts = _single(0);
        m.takerFeeAmounts = _single(0);
    }

    /// @dev User `leg.user` (0-2) trading exactly `leg.fill` shares of question `leg.q` at YES price `leg.yesPrice`:
    /// LONG BUY = buy YES, LONG SELL = sell NO, SHORT BUY = buy NO, SHORT SELL = sell YES. Sellers are given the
    /// shares. Returns the order and its making amount for that fill.
    function _participant(Leg memory leg) internal returns (OrderIntent memory order, uint256 making) {
        bool isYes = leg.isLong == leg.buys;
        uint256 cash = (isYes ? leg.yesPrice : 1e6 - leg.yesPrice) * leg.fill / 1e6;
        address user = [user1, user2, user3][leg.user];
        order.tokenId = negRiskAdapter.getPositionId(leg.q, isYes);
        order.side = leg.buys ? Side.BUY : Side.SELL;
        order.makerAmount = leg.buys ? cash : leg.fill;
        order.takerAmount = leg.buys ? leg.fill : cash;
        order.order =
            _buildOrder(user, uint8(order.side), order.makerAmount, order.takerAmount, leg.q, leg.isLong ? 0 : 1);
        // The exchange requires the cash amount to be exactly floor(price x quantity): set the price, don't derive it
        order.order.price = leg.yesPrice;
        order.order.signature = _sign([_user1PK, _user2PK, _user3PK][leg.user], order.order);
        if (!leg.buys) dealERC1155(address(ctf), user, order.tokenId, leg.fill);
        making = order.makerAmount;
    }

    function _hybrid(CrossMatchingAdapter a, CrossMatch memory m) internal {
        uint8 singles;
        for (uint256 i = 0; i < m.makers.length; i++) {
            if (m.makers[i].orderType == ICrossMatchingAdapter.OrderType.SINGLE) singles++;
        }
        a.hybridMatchOrders(marketId, m.taker, m.makers, m.takerFillAmounts, m.takerFeeAmounts, singles);
    }

    /*//////////////////////////////////////////////////////////////
                        ORDERS
    //////////////////////////////////////////////////////////////*/

    function _createAndSignOrder(
        address maker,
        uint256 tokenId,
        uint8 side,
        uint256 makerAmount,
        uint256 takerAmount,
        bytes32 questionIdParam,
        uint8 intent,
        uint256 privateKey
    ) internal view returns (OrderIntent memory orderIntent) {
        Order memory order = _buildOrder(maker, side, makerAmount, takerAmount, questionIdParam, intent);
        order.signature = _sign(privateKey, order);
        orderIntent = OrderIntent({
            tokenId: tokenId,
            side: Side(side),
            makerAmount: makerAmount,
            takerAmount: takerAmount,
            order: order
        });
    }

    function _buildOrder(
        address maker,
        uint8 side,
        uint256 makerAmount,
        uint256 takerAmount,
        bytes32 questionIdParam,
        uint8 intent
    ) internal pure returns (Order memory order) {
        bool buy = side == uint8(Side.BUY);
        uint256 price = buy ? (makerAmount * 1e6) / takerAmount : (takerAmount * 1e6) / makerAmount;
        bool isYes = intent == uint8(Intent.LONG) ? buy : !buy;
        order = Order({
            salt: 1,
            signer: maker,
            maker: maker,
            taker: address(0),
            price: isYes ? price : 1e6 - price,
            quantity: buy ? takerAmount : makerAmount,
            questionId: questionIdParam,
            intent: Intent(intent),
            signatureType: SignatureType.EOA,
            signature: new bytes(0)
        });
    }

    function _sign(uint256 privateKey, Order memory order) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(privateKey, ctfExchange.hashOrder(order));
        return abi.encodePacked(r, s, v);
    }

    function _single(uint256 a) internal pure returns (uint256[] memory values) {
        values = new uint256[](1);
        values[0] = a;
    }

    function _pair(uint256 a, uint256 b) internal pure returns (uint256[] memory values) {
        values = new uint256[](2);
        values[0] = a;
        values[1] = b;
    }
}

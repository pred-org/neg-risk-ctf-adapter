# CrossMatchingAdapter Business Logic Documentation

## Overview

The `CrossMatchingAdapter` is a smart contract that enables cross-matching of multiple orders across different questions within a NegRisk market. It allows users to trade conditional tokens (YES/NO tokens) across multiple questions simultaneously, creating a self-financing mechanism that balances token creation and distribution.

### Key Concepts

- **Cross-Matching**: Matching multiple orders across different questions in a single transaction
- **Self-Financing**: The adapter ensures that all WCOL minted is eventually burned, maintaining balance
- **Pivot Question**: One question used as the starting point for splitting positions to create YES/NO tokens
- **WCOL (Wrapped Collateral)**: Wrapped USDC used as collateral in the Conditional Tokens Framework (CTF)
- **Fees**: The operator sets a USDC fee for each fill. The exchange's maximum rate caps it, and it is paid to the adapter's fee receiver: by buyers on top of their cash, by sellers out of their proceeds. Fees are never taken in YES/NO tokens or WCOL

### Order Types

- **LONG Intent**:
  - BUY = Buy YES tokens
  - SELL = Sell NO tokens
- **SHORT Intent**:
  - BUY = Buy NO tokens
  - SELL = Sell YES tokens

---

## Constructor

### Function: `constructor`

**Functionality:**
Initializes the CrossMatchingAdapter contract with all required dependencies and sets up necessary approvals.

**Why Required:**
The constructor establishes the contract's immutable dependencies and configures token approvals needed for cross-matching operations. Without proper initialization, the adapter cannot interact with the CTF exchange, NegRisk adapter, or handle token transfers.

**Inputs:**

- `negOperator_` (NegRiskOperator): The NegRisk operator contract
- `ctfExchange_` (ICTFExchange): CTF exchange contract address
- `revNeg_` (IRevNegRiskAdapter): Reverse NegRisk adapter contract
- `feeReceiver_` (address): Receives every fee the adapter charges. Must not be zero (`InvalidFeeReceiver`); an admin can change it with `setFeeReceiver`

**Outputs:**
None (constructor)

**Key Operations:**

1. Stores immutable references to dependencies
2. Approves CTF contract for unlimited WCOL transfers
3. Approves NegRiskAdapter for unlimited USDC transfers
4. Sets approval for all tokens to revNeg and neg adapters

---

## Entry Point and Cross-Match Functions

### Function: `hybridMatchOrders`

**Functionality:**
The adapter's only entry point that moves assets (operator-only, `notPaused`, `nonReentrant`). The admin can stop it with `pauseTrading` and resume it with `unpauseTrading`; while the adapter is paused every call reverts `Paused`, and each exchange keeps its own pause for matches sent to it directly. It processes a mix of single orders (settled by the CTF exchange) and cross-match groups (settled by the adapter), and charges the fee the operator sets for each fill.

**Why Required:**
Handles simple single-order matches and complex cross-matching in one transaction. Single orders are batched into one exchange call; each cross-match group is settled on its own.

**Inputs:**

- `marketId` (bytes32): The market identifier
- `takerOrder` (ICTFExchange.OrderIntent): The taker's order intent
- `makerOrders` (MakerOrder[]): Maker groups. Each has `orders`, `orderType` (SINGLE or CROSS_MATCH), `makerFillAmounts` and `makerFeeAmounts` (one fill and one USDC fee per order)
- `takerFillAmounts` (uint256[]): The taker's fill amount for each group
- `takerFeeAmounts` (uint256[]): The taker's USDC fee for each group
- `singleOrderCount` (uint8): Number of SINGLE groups

**Outputs:**
None (external function)

**Key Operations:**

- Reverts `MakerFillLengthMismatch` if `takerFillAmounts` doesn't have one entry per group, and `MismatchedArrayLengths` if `takerFeeAmounts` doesn't, or if a group's `makerFillAmounts` or `makerFeeAmounts` doesn't have exactly one entry per order
- SINGLE groups (exactly one order, else `InvalidSingleOrderShape`) are batched into one `ctfExchange.matchOrders` call with their maker fees and the sum of their taker fees. The exchange validates those fees and pays them to its own fee receiver
- CROSS_MATCH groups go to `crossMatchLongOrders` or `crossMatchShortOrders` (by the taker's intent) with that group's taker fill and fee
- Reverts `SingleOrderCountMismatch` if `singleOrderCount` is wrong

**Gas and market size:**
A cross-match group needs one order for every unresolved question of the market, so its cost grows with the market. In local tests a LONG group of BUY orders cost about 256k gas of execution per question (2 questions: 0.63M, 10: 2.57M, 40: 10.26M, 64: 16.70M, 66: 17.17M), plus about 7k gas of calldata per order. SELL orders and SHORT groups cost differently, and all groups of one call add up. If the chain caps gas per transaction (for example the 16,777,216 cap of EIP-7825), a cross-match group over a market with more than about 60 unresolved questions can't be settled in one transaction, and the adapter has no way to split it. The matching engine should estimate the gas of each call before sending it, keep cross groups below the cap, and match larger markets with SINGLE groups only.

---

### Function: `crossMatchLongOrders`

**Functionality:**
Settles one CROSS_MATCH group for LONG intent orders (buy YES / sell NO) across the market's questions. Supports markets where some questions are resolved. Uses the taker's question as the pivot for splitting positions.

A BUY taker's order is a cash budget at a worst price, not a share cap, as on the exchange: it receives every share the makers trade and is charged only what the set costs it, so a better price delivers more shares than its signed `quantity`, and any unspent budget stays on the order.

**Why Required:**
Lets users trade several outcomes of one market against each other in a single settlement, with each party paying or receiving the price it signed and its own USDC fee.

**Inputs:**

- `marketId` (bytes32): The market identifier
- `takerOrder` (ICTFExchange.OrderIntent): The taker's order intent
- `makerGroup` (MakerOrder): The group's maker orders, fills and fees
- `takerFillAmount` (uint256): The taker's fill for this group
- `takerFeeAmount` (uint256): The taker's USDC fee for this group

**Outputs:**
None (internal function: reachable only through `hybridMatchOrders`, so it always runs under its `nonReentrant`)

**Key Operations:**

1. Validates each maker order with `performOrderChecks(order, makerFill, makerFee)`; the exchange caps each maker's fee on that order's own amounts. A SELL taker is validated and recorded on its whole fill with `performOrderChecks(order, fill, 0)`. A BUY taker gets every share the makers trade: after the makers are parsed it is validated and recorded on what the set costs it, `fill − makersIn` (its signed price for the shares if the makers alone pay for the set, the surplus being refunded), with `performOrderChecks(order, cost, 0)`. It reverts `AssetAccountingMismatch` if the cost is above what was sent and `TooLittleTokensReceived` if it is above the taker's worst price
2. Requires every maker leg to settle exactly the fill (`FillAmountMismatch`) and the combined YES price to be at least 1 (`InvalidCombinedPrice`)
3. Caps the taker's fee with `_validateTakerFee`
4. Executes the match via `_executeLongCrossMatch`
5. Clears the adapter via `_refundLeftoverTokens`

**Validation:**

- All unresolved questions must be present (`allUnresolvedQuestionsPresent`)
- Reverts `MarketAlreadyDetermined` if a question of the market has already resolved YES
- Every maker must be LONG like the taker (BUY YES or SELL NO); a SHORT maker reverts `SideNotSupported`
- Reverts if the fill amount is zero
- Reverts `UserIsPaused` (from the exchange's `performOrderChecks`) if any order's maker or signer, taker included, has paused its account on the exchange and the pause has taken effect

---

### Function: `crossMatchShortOrders`

**Functionality:**
Settles one CROSS_MATCH group for SHORT intent orders (buy NO / sell YES) across the market's questions. Supports markets where some questions are resolved. Splits every question's position and merges the YES set back into USDC.

A BUY taker's order is a cash budget at a worst price, not a share cap, as on the exchange: it receives every share the makers trade and is charged only what the set costs it, so a better price delivers more shares than its signed `quantity`, and any unspent budget stays on the order.

**Why Required:**
Lets users trade several outcomes of one market against each other in a single settlement, with each party paying or receiving the price it signed and its own USDC fee.

**Inputs:**

- `marketId` (bytes32): The market identifier
- `takerOrder` (ICTFExchange.OrderIntent): The taker's order intent
- `makerGroup` (MakerOrder): The group's maker orders, fills and fees
- `takerFillAmount` (uint256): The taker's fill for this group
- `takerFeeAmount` (uint256): The taker's USDC fee for this group

**Outputs:**
None (internal function: reachable only through `hybridMatchOrders`, so it always runs under its `nonReentrant`)

**Key Operations:**

1. Validates each maker order with `performOrderChecks(order, makerFill, makerFee)`; the exchange caps each maker's fee on that order's own amounts. A SELL taker is validated and recorded on its whole fill with `performOrderChecks(order, fill, 0)`. A BUY taker gets every share the makers trade: after the makers are parsed it is validated and recorded on what the set costs it, `makersIn`, with `performOrderChecks(order, cost, 0)`. It reverts `AssetAccountingMismatch` if the cost is above what was sent and `TooLittleTokensReceived` if it is above the taker's worst price
2. Requires every maker leg to settle exactly the fill (`FillAmountMismatch`) and the combined YES price to be at most 1 (`InvalidCombinedPrice`)
3. Caps the taker's fee with `_validateTakerFee`
4. Executes the match via `_executeShortCrossMatch`
5. Clears the adapter via `_refundLeftoverTokens`

**Validation:**

- All unresolved questions must be present (`allUnresolvedQuestionsPresent`)
- Reverts `MarketAlreadyDetermined` if a question of the market has already resolved YES
- Every maker must be SHORT like the taker (BUY NO or SELL YES); a LONG maker reverts `SideNotSupported`
- Reverts if the fill amount is zero
- Reverts `UserIsPaused` (from the exchange's `performOrderChecks`) if any order's maker or signer, taker included, has paused its account on the exchange and the pause has taken effect

---

### Function: `getCollateral`

**Functionality:**
Returns the address of the collateral token (WCOL) used by this adapter.

**Why Required:**
This function is required by the `AssetOperations` interface and allows external contracts to query which collateral token the adapter uses for operations.

**Inputs:**
None

**Outputs:**

- `address`: The address of the WrappedCollateral (WCOL) contract

---

### Function: `getCtf`

**Functionality:**
Returns the address of the Conditional Tokens Framework (CTF) contract used by this adapter.

**Why Required:**
This function is required by the `AssetOperations` interface and allows external contracts to query which CTF contract the adapter uses for token operations.

**Inputs:**
None

**Outputs:**

- `address`: The address of the ConditionalTokens contract


---

### Function: `getFeeReceiver` / `setFeeReceiver`

**Functionality:**
Read, and (admin only) change, the address that receives every fee the adapter charges. `setFeeReceiver` rejects the zero address (`InvalidFeeReceiver`) and emits `FeeReceiverUpdated`.

**Why Required:**
Fees go to one configurable address (a multisig Safe at deployment, the same one as the exchanges' fee receivers) instead of the NegRiskAdapter vault.

**Inputs:**

- `receiver` (address): The new fee receiver (setter only)

**Outputs:**

- `address`: The current fee receiver (getter only)

---

## Internal Functions

### Function: `_executeLongCrossMatch`

**Functionality:**
Core execution logic for LONG cross-matching. Implements a 5-step process:

1. Collect USDC from buyers and wrap to WCOL
2. Split pivot position to create YES + NO tokens
3. Convert NO tokens to YES tokens for other questions
4. Distribute YES tokens to buyers
5. Handle sell orders and burn excess WCOL

**Why Required:**
This function encapsulates the complex cross-matching logic for LONG orders. It ensures self-financing by properly managing WCOL minting and burning, and handles the token conversion process that enables cross-matching across multiple questions.

**Inputs:**

- `parsedOrders` (Parsed[]): Array of parsed order data
- `marketId` (bytes32): The market identifier
- `totalSellUSDC` (uint256): Total USDC amount needed for sell orders
- `fillAmount` (uint256): The fill amount for all orders

**Outputs:**
None (internal function)

**Process Flow:**

1. Collects USDC from all buyers and wraps to WCOL
2. Mints additional WCOL if needed for sell orders
3. Splits pivot position (taker's question) to create YES + NO tokens
4. Converts NO tokens from pivot to YES tokens for other questions
5. Distributes YES tokens to buyers (their fees were already paid in USDC)
6. Processes sell orders by merging NO tokens with YES tokens
7. Burns excess WCOL to maintain self-financing

---

### Function: `_executeShortCrossMatch`

**Functionality:**
Core execution logic for SHORT cross-matching. Processes orders where users buy NO tokens or sell YES tokens. The flow is reversed compared to LONG orders.

**Why Required:**
SHORT orders require different handling because the token flow is reversed. This function manages the collection of NO tokens, distribution to buyers, and merging of YES tokens for sellers.

**Inputs:**

- `parsedOrders` (Parsed[]): Array of parsed order data
- `marketId` (bytes32): The market identifier
- `totalSellUSDC` (uint256): Total USDC amount needed for sell orders
- `fillAmount` (uint256): The fill amount for all orders

**Outputs:**
None (internal function)

**Process Flow:**

1. Collects USDC from buyers
2. Mints WCOL for the total operation amount
3. Splits positions for all questions to create YES + NO tokens
4. Distributes NO tokens to buyers (for buy orders)
5. Merges NO tokens with YES tokens for sellers (for sell orders)
6. Merges all YES tokens to get USDC
7. Wraps generated USDC to WCOL
8. Burns all WCOL to maintain self-financing

---

### Function: `_collectAllFunds`

**Functionality:**
Collects every participant's side of the trade before any position is created: USDC (plus its fee) from buyers, shares from sellers.

**Why Required:**
Cross-matching needs WCOL (the CTF collateral) for splits and the sellers' shares for merges. Buyer fees are paid out here, so fee money never funds a split, mint or refund.

**Inputs:**

- `parsedOrders` (Parsed[]): Parsed taker and maker orders
- `fillAmount` (uint256): Shares each order settles
- `isShort` (bool): SHORT buyers pay `counterPayAmount` (the NO price); LONG buyers pay `payAmount` (the YES price)

**Outputs:**
None (internal function)

**Key Operations:**

- BUY: pulls `cash + fee` USDC from the buyer in one transfer, wraps only `cash` into WCOL, and pays the fee to the fee receiver in USDC (`_chargeFee`)
- SELL: pulls `fillAmount` shares from the seller (NO for LONG, YES for SHORT)

---

### Function: `_parseOrder`

**Functionality:**
Parses an order intent into a structured `Parsed` object containing all relevant information for cross-matching operations.

**Why Required:**
This function normalizes order data and extracts key information (maker, side, price, amounts, question ID, fees) in a consistent format. It also validates that the token ID matches the expected position ID for the question.

**Inputs:**

- `order` (ICTFExchange.OrderIntent): The order intent to parse
- `fillAmount` (uint256): The fill amount for the order

**Outputs:**

- `Parsed`: Struct containing:
  - `maker` (address): Order maker address
  - `side` (uint8): BUY (0) or SELL (1)
  - `tokenId` (uint256): Position token ID
  - `priceQ6` (uint256): Price in 6-decimal fixed point
  - `payAmount` (uint256): USDC amount to pay (for buy orders)
  - `counterPayAmount` (uint256): USDC amount to return (for sell orders)
  - `questionId` (bytes32): Question identifier
  - `feeAmount` (uint256): The order's USDC fee for this fill (set by the caller from the operator's fee arrays)
  - `makingAmount` / `takingAmount` (uint256): The fill's making amount and the exchange's taking amount for it
  - `orderHash` (bytes32): The order hash

**Key Operations:**

1. Calculates pay amounts based on price and fill amount
2. Determines if token is YES or NO based on intent and side
3. Validates token ID matches expected position ID
4. Returns structured parsed data

---

### Function: `_handleBuyOrders` / `_processBuyOrder`

**Functionality:**
Delivers YES tokens to the buyers of a LONG cross-match after positions are converted.

**Why Required:**
After the pivot split and conversion, the adapter holds one YES of each question per share. Each buyer receives the one it bought.

**Inputs:**

- `parsedOrders` (Parsed[]) / `order` (Parsed): Parsed order data
- `fillAmount` (uint256): Shares each order settles

**Outputs:**
None (internal function)

**Key Operations:**

- Transfers all `fillAmount` YES tokens to each buying maker, and then to a buying taker
- Takes no fee in tokens: the buyer's fee was paid in USDC when its cash was collected
- Emits `OrderFilled` with the order's USDC fee

---

### Function: `_distributeNoTokens`

**Functionality:**
Delivers NO tokens to the buyers of a SHORT cross-match after positions are split.

**Why Required:**
In SHORT orders, users buy NO tokens. Splitting each question's position creates them in the adapter.

**Inputs:**

- `order` (Parsed): Parsed order data
- `fillAmount` (uint256): Shares the order settles

**Outputs:**
None (internal function)

**Key Operations:**

- Transfers all `fillAmount` NO tokens to the buyer
- Takes no fee in tokens: the buyer's fee was paid in USDC when its cash was collected

---

### Function: `_mergeNoTokens`

**Functionality:**
Pays a seller of YES tokens in a SHORT cross-match: merges the adapter's NO with the seller's YES into WCOL, then pays the seller its proceeds less its fee.

**Why Required:**
A YES seller's shares only turn into collateral once merged with the matching NO from the split.

**Inputs:**

- `order` (Parsed): Parsed order data
- `fillAmount` (uint256): Shares the order settles

**Outputs:**
None (internal function)

**Key Operations:**

1. Merges `fillAmount` NO (from the split) with the seller's YES (collected in `_collectAllFunds`) into WCOL
2. Pays `payAmount − fee` to the seller and the fee to the fee receiver, both as USDC (`_payProceeds`). Reverts `FeeExceedsProceeds` if the fee is larger than the proceeds

---

### Function: `_handleSellOrders`

**Functionality:**
Pays every SELL maker in a LONG cross-match.

**Why Required:**
Centralises seller payouts so every seller is handled the same way.

**Inputs:**

- `parsedOrders` (Parsed[]): Array of parsed order data
- `fillAmount` (uint256): Shares each order settles

**Outputs:**
None (internal function)

**Key Operations:**

- For each SELL maker, calls `_processSellOrder` and emits `OrderFilled` with its USDC fee

---

### Function: `_processSellOrder`

**Functionality:**
Pays one seller of NO tokens in a LONG cross-match: merges the seller's NO with the YES created by the conversion into WCOL, then pays the seller its proceeds less its fee.

**Why Required:**
A NO seller's shares only turn into collateral once merged with the matching YES.

**Inputs:**

- `order` (Parsed): Parsed order data (must be a SELL order)
- `fillAmount` (uint256): Shares the order settles

**Outputs:**
None (internal function)

**Key Operations:**

1. Reverts `OrderNotSell` if the order is not a SELL
2. Merges `fillAmount` NO (collected in `_collectAllFunds`) with YES into WCOL
3. Pays `counterPayAmount − fee` to the seller and the fee to the fee receiver, both as USDC (`_payProceeds`). Reverts `FeeExceedsProceeds` if the fee is larger than the proceeds

---

### Function: `_getQuestionIndexFromPositionId`

**Functionality:**
Maps a position ID to its corresponding question index within a market. This is used to determine which question a position belongs to.

**Why Required:**
Position IDs are used throughout the CTF, but sometimes we need to know which question index they correspond to within a market. This function provides that mapping, enabling operations like pivot selection and position conversion.

**Inputs:**

- `positionId` (uint256): The position token ID to map
- `marketId` (bytes32): The market ID for context

**Outputs:**

- `uint8`: The question index (0-based) within the market

**Key Operations:**

1. Gets total question count for the market
2. Iterates through all questions
3. Checks if position ID matches YES or NO position for each question
4. Returns the matching question index
5. Reverts if no match is found

---

### Function: `_refundLeftoverTokens`

**Functionality:**
Runs at the end of every cross-match group and leaves the adapter holding nothing: WCOL goes to the taker, a selling taker's leftover shares go back to it, and any USDC goes to the fee receiver.

**Why Required:**
A BUY taker's surplus (prices summing above 1) is refunded here as WCOL. A match never leaves USDC behind, so any USDC found was sent to the adapter by mistake; the fee receiver can return it.

**Inputs:**

- `takerOrder` (ICTFExchange.OrderIntent): The taker's order intent

**Outputs:**
None (internal function)

**Key Operations:**

- BUY taker: unwraps the adapter's whole WCOL balance to the taker
- SELL taker: returns the adapter's balance of the taker's token to it (its surplus was already paid with its proceeds)
- Sends the adapter's whole USDC balance to the fee receiver. No `FeeCharged` is emitted: it is not a fee

---

### Function: `_validateTakerFee`

**Functionality:**
Caps the taker's fee on the cash it actually spends (BUY) or receives (SELL) in this group, not on its limit price.

**Why Required:**
The exchange caps a taker's fee on its actual cash after settlement. The adapter computes the same amount from the orders' prices before settlement, so USDC or WCOL already in the adapter can't change it.

**Inputs:**

- `parsedOrders` (Parsed[]): Parsed taker (index 0) and maker orders
- `fillAmount` (uint256): Shares each order settles
- `isLong` (bool): The group's intent

**Outputs:**
None (internal view function)

**Key Operations:**

- Returns at once for a zero fee, which always passes
- `makersIn` = the makers' YES-side cash: `payAmount` for a maker trading YES (LONG BUY, SHORT SELL), `fill − counterPayAmount` for one trading NO
- Taker cash: `makersIn` for a LONG SELL or SHORT BUY taker; `fill − makersIn` (0 if negative) for a LONG BUY or SHORT SELL taker
- Calls `ctfExchange.validateFee(fee, cash)`, which reverts `FeeExceedsMaxRate` above the exchange's maximum rate

---

### Function: `_payProceeds`

**Functionality:**
Pays a seller (maker or taker) its proceeds less its fee, and the fee to the fee receiver, both in USDC.

**Why Required:**
One payout path for every seller keeps the fee handling identical on LONG and SHORT, maker and taker.

**Inputs:**

- `seller` (address): The seller
- `proceeds` (uint256): The seller's proceeds, held by the adapter as WCOL
- `feeAmount` (uint256): The seller's USDC fee

**Outputs:**
None (internal function)

**Key Operations:**

- Reverts `FeeExceedsProceeds` if the fee is larger than the proceeds (needed when the exchange's cap is 0, i.e. disabled)
- Unwraps `proceeds − fee` to the seller as USDC, then charges the fee from WCOL (`_chargeFee`)

---

### Function: `_chargeFee`

**Functionality:**
The one place fees are paid: sends the fee to the fee receiver in USDC and emits `FeeCharged(receiver, amount)`. Does nothing for a zero fee.

**Why Required:**
Every fee reaches the receiver the same way and is visible as one event, whichever side paid it.

**Inputs:**

- `feeAmount` (uint256): The fee
- `fromWcol` (bool): true for a SELL fee held as WCOL (unwrapped to the receiver); false for a BUY fee pulled as USDC (transferred)

**Outputs:**
None (internal function)

---

### Function: `_mergePositions`

**Functionality:**
Internal wrapper for merging conditional token positions using the CTF contract.

**Why Required:**
This function provides a clean interface for merging positions while using the correct parameters (WCOL collateral, partition, etc.). It abstracts away the complexity of the CTF merge operation.

**Inputs:**

- `_conditionId` (bytes32): The condition ID to merge positions for
- `_amount` (uint256): The amount of tokens to merge

**Outputs:**
None (internal function)

**Key Operations:**
Calls `ctf.mergePositions` with WCOL as collateral and the partition helper

---

### Function: `_splitPosition`

**Functionality:**
Internal wrapper for splitting conditional token positions using the CTF contract.

**Why Required:**
This function provides a clean interface for splitting positions while using the correct parameters (WCOL collateral, partition, etc.). It abstracts away the complexity of the CTF split operation.

**Inputs:**

- `_conditionId` (bytes32): The condition ID to split positions for
- `_amount` (uint256): The amount of tokens to split

**Outputs:**
None (internal function)

**Key Operations:**
Calls `ctf.splitPosition` with WCOL as collateral and the partition helper

---

## Validation Functions

### Function: `validateAllUnresolvedQuestionsPresentLength`

**Functionality:**
Validates that the orders (taker included) cover exactly the market's unresolved questions: one order per unresolved question, none on a resolved question, none on the same question twice, none from another market.

**Why Required:**
A LONG cross-match converts the pivot's NO into a YES for every other question, so an order on a resolved question in place of a missing unresolved one would still settle: the buyer pays for a worthless YES and the missing question's YES is left in the adapter. A SHORT cross-match would fail deep inside the CTF instead. Checking the exact set rejects both up front. A count alone is not enough.

**Inputs:**

- `marketId` (bytes32): The market identifier
- `takerOrder` (OrderIntent): The taker's order
- `makerOrders` (OrderIntent[]): The group's maker orders

**Outputs:**
None (internal view function)

**Key Operations:**

1. Builds a bitmask of the market's unresolved questions (bit i = question i unresolved)
2. Builds a bitmask of the orders' questions, taker first; each question must belong to `marketId` and appear once
3. Requires the two bitmasks to be equal
4. Reverts with `MissingUnresolvedQuestion` otherwise

---

### Function: `_isQuestionUnresolved`

**Functionality:**
Checks if a question is currently unresolved: its CTF condition has no payouts yet (`payoutDenominator == 0`).

**Why Required:**
Cross-matching should only process orders for unresolved questions. Resolved questions have different payout mechanisms and should not be included in cross-matching operations.

**Inputs:**

- `questionId` (bytes32): The question ID to check

**Outputs:**

- `bool`: True if the question is unresolved, false if resolved

**Key Operations:**

1. Gets the question's condition id from the NegRiskAdapter
2. Returns true if the condition's `payoutDenominator` is 0 (not resolved on the CTF), false otherwise

---

## Modifiers

### Modifier: `allUnresolvedQuestionsPresent`

**Functionality:**
Runs `validateAllUnresolvedQuestionsPresentLength` with the taker order and the group's maker orders before executing a cross-match.

**Why Required:**
Prevents cross-matches whose orders don't cover exactly the unresolved questions, which could sell a resolved question's worthless YES or leave positions in the adapter.

**Usage:**
Applied to `crossMatchLongOrders` and `crossMatchShortOrders` functions

---

## Error Definitions

- `UnsupportedToken()`: Order token ID is not recognized as YES or NO
- `SideNotSupported()`: Only BUY-YES and SELL-NO are supported in this adapter
- `PriceOutOfRange()`: Price must be ≤ 1
- `BootstrapShortfall()`: Not enough buyer USDC to bootstrap pivot split
- `SupplyInvariant()`: Insufficient YES supply computed
- `NotSelfFinancing()`: Net WCOL minted ≠ 0 after operations
- `InvalidFillAmount()`: Fill amount is invalid (zero or exceeds order quantity)
- `InvalidCombinedPrice()`: Combined price of all orders must equal total shares
- `InsufficientUSDCBalance()`: Insufficient USDC balance for WCOL minting
- `InvalidUSDCBalance()`: Invalid USDC balance for WCOL minting
- `MissingUnresolvedQuestion()`: Some unresolved questions are missing from orders
- `MismatchedArrayLengths()`: A fee or fill array doesn't have one entry per group or per order
- `FeeExceedsProceeds()`: A seller's fee is larger than its proceeds
- `FeeExceedsMaxRate()` (from the exchange): A fee is above the exchange's maximum rate for that party's cash
- `InvalidFeeReceiver()`: The fee receiver would be the zero address

---

## Key Design Principles

1. **Self-Financing**: All WCOL minted during operations must be burned by the end, ensuring no net token creation
2. **Price Validation**: Combined prices of all orders must equal 1, ensuring balanced cross-matching
3. **Complete Coverage**: All unresolved questions must be present in orders for cross-matching to work
4. **Fees in USDC, set by the operator**: Every fee is a USDC amount chosen by the operator for each fill, capped by the exchange's maximum rate, and paid to the fee receiver with a `FeeCharged` event. Buyers pay it on top of their cash, sellers out of their proceeds; no fee is ever taken in YES/NO tokens or WCOL
5. **Pivot-Based Conversion**: Uses one question as a pivot to create initial tokens, then converts to other questions
6. **Reentrancy Protection**: `hybridMatchOrders`, the only entry point, is `nonReentrant`; the cross-match functions are internal

---

## Order Flow Examples

### Example 1: All Buy Orders (LONG)

1. 4 users want to buy Yes1, Yes2, Yes3, Yes4
2. Collect USDC from all 4 buyers
3. Wrap USDC to WCOL
4. Split pivot position (Yes1) to get Yes1 + No1
5. Convert No1 to Yes2 + Yes3 + Yes4
6. Distribute Yes tokens to respective buyers

### Example 2: Mixed Buy/Sell Orders (LONG)

1. Users buying Yes1/Yes3, selling No2/No4
2. Collect USDC from buyers
3. Collect NO tokens from sellers
4. Split pivot position to create tokens
5. Convert and distribute YES tokens to buyers
6. Merge NO tokens with YES tokens for sellers
7. Return USDC to sellers
8. Burn excess WCOL

### Example 3: SHORT Orders

1. Users buying NO tokens or selling YES tokens
2. Collect USDC from buyers
3. Split all positions to create YES + NO tokens
4. Distribute NO tokens to buyers
5. Merge NO tokens with YES tokens for sellers
6. Merge remaining YES tokens to get USDC
7. Return USDC to sellers
8. Burn all WCOL

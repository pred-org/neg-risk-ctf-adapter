# CrossMatchingAdapter Business Logic Documentation

## Overview

The `CrossMatchingAdapter` enables cross-matching of multiple orders across different questions within a NegRisk market, allowing users to trade conditional tokens (YES/NO tokens) across multiple questions simultaneously. The adapter implements a self-financing mechanism that balances token creation and distribution.

### Key Concepts

- **Cross-Matching**: Matching multiple orders across different questions in a single transaction
- **Self-Financing**: All WCOL minted during operations must be burned by the end, ensuring no net token creation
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

### Expected Contract Behaviors

- **NegRiskAdapter**: Provides position splitting, merging, and conversion operations
- **RevNegRiskAdapter**: Provides YES token merging operations
- **CTFExchange**: Validates orders and caps maker fees (`performOrderChecks`), exposes the fee cap (`validateFee`), and settles single orders with their fees (`matchOrders`)
- **WrappedCollateral**: Manages USDC wrapping/unwrapping with mint/burn capabilities
- **ConditionalTokens**: Core CTF contract for position splitting and merging

---

## Constructor

### Function: `constructor`

**Functionality:**
Initializes the adapter with required dependencies and sets up token approvals.

**Why Required:**
Establishes immutable dependencies and configures approvals needed for cross-matching operations.

**Inputs:**

- `negOperator_` (NegRiskOperator): The NegRisk operator contract
- `ctfExchange_` (ICTFExchange): CTF exchange contract address
- `revNeg_` (IRevNegRiskAdapter): Reverse NegRisk adapter contract
- `feeReceiver_` (address): Receives every fee the adapter charges. Must not be zero (`InvalidFeeReceiver`); an admin can change it with `setFeeReceiver`

**Note:** USDC address is derived from `neg.col()` during construction

**Outputs:**
None (constructor)

**Expected Approvals:**

- CTF contract approved for unlimited WCOL transfers
- NegRiskAdapter approved for unlimited USDC transfers
- CTF approval for all tokens to revNeg and neg adapters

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

**Expected Behavior:**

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

**Expected Behavior:**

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

**Expected Behavior:**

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
Required by the `AssetOperations` interface for external contracts to query the collateral token.

**Inputs:**
None

**Outputs:**

- `address`: The address of the WrappedCollateral (WCOL) contract

---

### Function: `getCtf`

**Functionality:**
Returns the address of the Conditional Tokens Framework (CTF) contract used by this adapter.

**Why Required:**
Required by the `AssetOperations` interface for external contracts to query the CTF contract.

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
Core execution logic for LONG cross-matching. Handles USDC collection, position splitting, token conversion, distribution, and self-financing.

**Why Required:**
Encapsulates the cross-matching logic for LONG orders, ensuring self-financing by managing WCOL minting and burning.

**Inputs:**

- `parsedOrders` (Parsed[]): Array of parsed order data
- `marketId` (bytes32): The market identifier
- `totalSellUSDC` (uint256): Total USDC amount needed for sell orders
- `fillAmount` (uint256): The fill amount for all orders

**Outputs:**
None (internal function)

**Expected Behavior:**

- Collects USDC from buyers and wraps to WCOL
- Mints WCOL if needed for sell orders
- Splits pivot position (taker's question) to create YES + NO tokens
- Converts NO tokens from pivot to YES tokens for other questions
- Distributes YES tokens to buyers (their fees were already paid in USDC)
- Processes sell orders by merging NO tokens with YES tokens
- Burns excess WCOL to maintain self-financing

**Self-Financing Invariant:**
All WCOL minted must be burned by the end of the operation.

---

### Function: `_executeShortCrossMatch`

**Functionality:**
Core execution logic for SHORT cross-matching. Processes orders where users buy NO tokens or sell YES tokens.

**Why Required:**
SHORT orders require different handling due to reversed token flow (NO tokens for buyers, YES tokens for sellers).

**Inputs:**

- `parsedOrders` (Parsed[]): Array of parsed order data
- `marketId` (bytes32): The market identifier
- `totalSellUSDC` (uint256): Total USDC amount needed for sell orders
- `fillAmount` (uint256): The fill amount for all orders

**Outputs:**
None (internal function)

**Expected Behavior:**

- Collects USDC from buyers
- Mints WCOL for the total operation amount
- Splits positions for all questions to create YES + NO tokens
- Distributes NO tokens to buyers (for buy orders)
- Merges NO tokens with YES tokens for sellers (for sell orders)
- Merges all remaining YES tokens to get USDC
- Burns all WCOL to maintain self-financing

**Self-Financing Invariant:**
All WCOL minted must be burned by the end of the operation.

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

**Expected Behavior:**

- BUY: pulls `cash + fee` USDC from the buyer in one transfer, wraps only `cash` into WCOL, and pays the fee to the fee receiver in USDC (`_chargeFee`)
- SELL: pulls `fillAmount` shares from the seller (NO for LONG, YES for SHORT)

---

### Function: `_parseOrder`

**Functionality:**
Parses an order intent into a structured `Parsed` object containing all relevant information for cross-matching operations.

**Why Required:**
Normalizes order data and extracts key information in a consistent format. Validates token ID matches expected position ID.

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

**Validation:**

- Reverts if token ID does not match expected position ID for the question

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

**Expected Behavior:**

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

**Expected Behavior:**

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

**Expected Behavior:**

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

**Expected Behavior:**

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

**Expected Behavior:**

1. Reverts `OrderNotSell` if the order is not a SELL
2. Merges `fillAmount` NO (collected in `_collectAllFunds`) with YES into WCOL
3. Pays `counterPayAmount − fee` to the seller and the fee to the fee receiver, both as USDC (`_payProceeds`). Reverts `FeeExceedsProceeds` if the fee is larger than the proceeds

---

### Function: `_getQuestionIndexFromPositionId`

**Functionality:**
Maps a position ID to its corresponding question index within a market.

**Why Required:**
Enables operations like pivot selection and position conversion by determining which question a position belongs to.

**Inputs:**

- `positionId` (uint256): The position token ID to map
- `marketId` (bytes32): The market ID for context

**Outputs:**

- `uint8`: The question index (0-based) within the market

**Expected Behavior:**

- Iterates through all questions in the market
- Checks if position ID matches YES or NO position for each question
- Returns matching question index
- Reverts with `UnsupportedToken` if no match found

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

**Expected Behavior:**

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

**Expected Behavior:**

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

**Expected Behavior:**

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
Wrapper for merging conditional token positions using the CTF contract.

**Why Required:**
Provides a clean interface for merging positions with correct parameters (WCOL collateral, partition).

**Inputs:**

- `_conditionId` (bytes32): The condition ID to merge positions for
- `_amount` (uint256): The amount of tokens to merge

**Outputs:**
None (internal function)

**Expected Behavior:**
Calls `ctf.mergePositions` with WCOL as collateral and the partition helper

---

### Function: `_splitPosition`

**Functionality:**
Wrapper for splitting conditional token positions using the CTF contract.

**Why Required:**
Provides a clean interface for splitting positions with correct parameters (WCOL collateral, partition).

**Inputs:**

- `_conditionId` (bytes32): The condition ID to split positions for
- `_amount` (uint256): The amount of tokens to split

**Outputs:**
None (internal function)

**Expected Behavior:**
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

**Validation:**

1. Builds a bitmask of the market's unresolved questions (bit i = question i unresolved)
2. Builds a bitmask of the orders' questions, taker first; each question must belong to `marketId` and appear once
3. Requires the two bitmasks to be equal
4. Reverts with `MissingUnresolvedQuestion` otherwise

---

### Function: `_isQuestionUnresolved`

**Functionality:**
Checks if a question is currently unresolved.

**Why Required:**
Cross-matching should only process orders for unresolved questions.

**Inputs:**

- `questionId` (bytes32): The question ID to check

**Outputs:**

- `bool`: True if the question is unresolved, false if resolved

**Expected Behavior:**

- Returns true while the question's CTF condition has no payouts (`payoutDenominator == 0`), including when the oracle has reported but `resolveQuestion` has not been called yet
- Returns false once the condition is resolved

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

## Key Design Principles

1. **Self-Financing**: All WCOL minted during operations must be burned by the end, ensuring no net token creation
2. **Price Validation**: Combined prices of all orders must be greater than or equal to 1, ensuring balanced cross-matching
3. **Complete Coverage**: All unresolved questions must be present in orders for cross-matching to work
4. **Fees in USDC, set by the operator**: Every fee is a USDC amount chosen by the operator for each fill, capped by the exchange's maximum rate, and paid to the fee receiver with a `FeeCharged` event. Buyers pay it on top of their cash, sellers out of their proceeds; no fee is ever taken in YES/NO tokens or WCOL
5. **Pivot-Based Conversion**: Uses one question as a pivot to create initial tokens, then converts to other questions
6. **Reentrancy Protection**: `hybridMatchOrders`, the only entry point, is `nonReentrant`; the cross-match functions are internal

---

## Critical Invariants

1. **WCOL Balance**: After any cross-matching operation, the adapter's WCOL balance should return to zero (all minted WCOL must be burned)
2. **Price Sum**: For all orders in a cross-match, `sum(prices) >= 1` (in 6-decimal fixed point)
3. **Question Coverage**: For a market with N unresolved questions, exactly N orders must be provided, one on each unresolved question (taker included): none on a resolved question, none twice, none from another market
4. **Token Conservation**: All tokens created must be distributed or burned (no tokens left in adapter after operation)
5. **Fee Accounting**: Every fee is paid in USDC to the fee receiver exactly once, with a `FeeCharged` event; fees never change share amounts or WCOL supply. The adapter ends every cross-match with no USDC, WCOL or positions (stray USDC goes to the fee receiver, stray WCOL to the taker)

---

## Order Flow Scenarios

### Scenario 1: All Buy Orders (LONG)

- 4 users want to buy Yes1, Yes2, Yes3, Yes4
- Collect USDC from all buyers
- Split pivot position to create tokens
- Convert NO tokens to YES tokens for other questions
- Distribute YES tokens to buyers

### Scenario 2: Mixed Buy/Sell Orders (LONG)

- Users buying Yes1/Yes3, selling No2/No4
- Collect USDC from buyers and NO tokens from sellers
- Split pivot position to create tokens
- Convert and distribute YES tokens to buyers
- Merge NO tokens with YES tokens for sellers
- Return USDC to sellers
- Burn excess WCOL

### Scenario 3: SHORT Orders

- Users buying NO tokens or selling YES tokens
- Collect USDC from buyers
- Split all positions to create YES + NO tokens
- Distribute NO tokens to buyers
- Merge NO tokens with YES tokens for sellers
- Merge remaining YES tokens to get USDC
- Return USDC to sellers
- Burn all WCOL

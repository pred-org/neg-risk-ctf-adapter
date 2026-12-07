# NegRiskOperator

The NegRiskOperator is a permissioned controller for interacting with the NegRiskAdapter. The NegRiskOperator serves as the creator and maintainer for PRED's neg risk markets and questions.

The admin may flag individual questions, which will prevent them from resolving normally. Additionally, flagged questions may be _emergency resolved_ manually by the admin. There is no delay: a flagged question can be emergency resolved as soon as it is flagged.

## Constuctor

Sets the immutable value of the NegRiskAdapter.

### Parameters

```[solidity]
address _nrAdapter
```

## `setOracle`

Set the value of the oracle resolution source for all neg risk markets. Reverts if already set to a non-zero value.

### Parameters

```[solidity]
address _oracle
```

## `prepareMarket`

Proxies the NegRisk `prepareMarket` function. The result is that the NegRiskOperator is the creator of the market, and has the ability to prepare and resolve questions for the market.

### Parameters

```[solidity]
uint256 _feeBips
bytes _data
```

## `prepareQuestion`

Proxies the NegRisk `prepareQuestion` function.

RequestIds are provided which link an oracle request to the specific question. For NegRisk questions, requestIds always differ from questionIds, and the request must be made specifically _before_ the question is prepared.

If the requestId has already been used for some question, the function will revert.

### Parameters

```[solidity]
bytes32 _marketId
bytes _data
bytes32 _requestId
```

## `resolveQuestion`

Resolves a question on the NegRiskAdapter once the oracle has reported the outcome via `reportPayouts`.

Anyone can call `resolveQuestion` as soon as the oracle has reported; there is no delay between `reportPayouts` and `resolveQuestion`. The only way to hold back a report is for the admin to flag the question before it is resolved, then resolve it with `emergencyResolveQuestion`.

## `reportPayouts`

Receives the result of a question from the oracle. The oracle is expected to respond with a length two array of uint256s, `[RESULT_DENOMINATOR, 0]` if yes, `[0, RESULT_DENOMINATOR]` if no, where `RESULT_DENOMINATOR = 1_000_000`. No other payouts are considered valid.

### Parameters

```[solidity]
bytes32 _requestId
uint256[] calldata _payouts
```

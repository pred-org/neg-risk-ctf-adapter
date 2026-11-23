// SPDX-License-Identifier: MIT
pragma solidity 0.8.19;

import {CrossMatchingAdapterTestBase} from "src/test/CrossMatchingAdapter/CrossMatchingAdapterTestBase.sol";
import {CrossMatchingAdapter} from "src/CrossMatchingAdapter.sol";
import {ICTFExchange} from "src/interfaces/ICTFExchange.sol";
import {IRevNegRiskAdapter} from "src/interfaces/IRevNegRiskAdapter.sol";
import {DeployLib} from "src/dev/libraries/DeployLib.sol";
import {CTFExchange} from "lib/ctf-exchange/src/exchange/CTFExchange.sol";
import {IFeesEE} from "lib/ctf-exchange/src/exchange/interfaces/IFees.sol";
import {IAuthEE} from "lib/ctf-exchange/src/exchange/interfaces/IAuth.sol";
import {DeployCrossMatchingAdapter} from "scripts/DeployCrossMatchingAdapter.s.sol";

/// @notice The adapter's own admin-settable fee receiver.
contract CrossMatchingAdapterFeeReceiverTest is CrossMatchingAdapterTestBase {
    event FeeReceiverUpdated(address indexed feeReceiver);

    function test_feeReceiver_setAtDeployment() public {
        assertEq(adapter.getFeeReceiver(), feeReceiver);
    }

    function test_constructor_zeroReceiver_reverts() public {
        vm.expectRevert(IFeesEE.InvalidFeeReceiver.selector);
        new CrossMatchingAdapter(
            negRiskOperator,
            ICTFExchange(address(ctfExchange)),
            IRevNegRiskAdapter(address(revNegRiskAdapter)),
            address(0)
        );
    }

    function test_setFeeReceiver_onlyAdmin_zero_emits() public {
        address newReceiver = makeAddr("newReceiver");

        vm.expectRevert(IAuthEE.NotAdmin.selector);
        vm.prank(user1);
        adapter.setFeeReceiver(newReceiver);

        vm.expectRevert(IFeesEE.InvalidFeeReceiver.selector);
        adapter.setFeeReceiver(address(0));

        vm.expectEmit(true, true, true, true, address(adapter));
        emit FeeReceiverUpdated(newReceiver);
        adapter.setFeeReceiver(newReceiver);
        assertEq(adapter.getFeeReceiver(), newReceiver);
    }

    /// The deployment script compiles against the current constructor and passes the fee receiver through.
    function test_deployScript_setsFeeReceiver() public {
        address feeSafe = makeAddr("feeSafe");
        DeployCrossMatchingAdapter script = new DeployCrossMatchingAdapter();

        vm.expectRevert("Invalid fee receiver address");
        script.deploy(address(negRiskOperator), address(ctfExchange), address(revNegRiskAdapter), address(0));

        address deployed =
            script.deploy(address(negRiskOperator), address(ctfExchange), address(revNegRiskAdapter), feeSafe);
        assertEq(CrossMatchingAdapter(deployed).getFeeReceiver(), feeSafe);
    }

    /// Every fee-collecting contract deployed with one Safe reports that same receiver.
    function test_deploymentReceiversMatch() public {
        address safe = makeAddr("feeSafe");
        CTFExchange exchange = new CTFExchange(address(usdc), address(ctf), address(0), address(0), safe);
        address negRiskExchange = DeployLib.deployNegRiskCtfExchange({
            _collateral: address(usdc),
            _negRiskAdapter: address(negRiskAdapter),
            _ctf: address(ctf),
            _proxyFactory: address(0),
            _safeFactory: address(0),
            _feeReceiver: safe
        });
        CrossMatchingAdapter crossMatcher = new CrossMatchingAdapter(
            negRiskOperator, ICTFExchange(negRiskExchange), IRevNegRiskAdapter(address(revNegRiskAdapter)), safe
        );

        assertEq(exchange.getFeeReceiver(), safe, "CTFExchange");
        assertEq(ICTFExchange(negRiskExchange).getFeeReceiver(), safe, "NegRiskCtfExchange");
        assertEq(crossMatcher.getFeeReceiver(), safe, "CrossMatchingAdapter");
    }
}

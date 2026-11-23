// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import {Test} from "../../../lib/forge-std/src/Test.sol";
import {ICTFExchange} from "../../interfaces/index.sol";
import {DeployLib} from "../../dev/libraries/DeployLib.sol";
import {USDC} from "../mock/USDC.sol";
import {DeployNegRiskCtfExchange} from "../../../scripts/DeployNegRiskCtfExchange.s.sol";

/// @notice The deployment script compiles against the current constructor and passes the fee receiver through.
contract DeployNegRiskCtfExchangeScript_Test is Test {
    function test_deployScript_setsFeeReceiver() public {
        address ctf = DeployLib.deployConditionalTokens();
        address usdc = address(new USDC());
        address negRiskAdapter =
            DeployLib.deployNegRiskAdapter({_ctf: ctf, _collateral: usdc, _vault: vm.createWallet("vault").addr});
        address feeSafe = vm.createWallet("feeSafe").addr;

        DeployNegRiskCtfExchange script = new DeployNegRiskCtfExchange();
        vm.expectRevert("Invalid fee receiver address");
        script.deploy(usdc, ctf, negRiskAdapter, address(1), address(2), address(0));

        address exchange = script.deploy(usdc, ctf, negRiskAdapter, address(1), address(2), feeSafe);
        assertEq(ICTFExchange(exchange).getFeeReceiver(), feeSafe);
    }
}

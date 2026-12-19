// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {AgenticEscrow, IERC20} from "../contracts/AgenticEscrow.sol";

contract MockUSDC {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function decimals() external pure returns (uint8) { return 6; }
    function mint(address to, uint256 a) external { balanceOf[to] += a; }
    function approve(address s, uint256 a) external returns (bool) { allowance[msg.sender][s] = a; return true; }
    function transfer(address to, uint256 a) external returns (bool) {
        balanceOf[msg.sender] -= a; balanceOf[to] += a; return true;
    }
    function transferFrom(address f, address to, uint256 a) external returns (bool) {
        allowance[f][msg.sender] -= a; balanceOf[f] -= a; balanceOf[to] += a; return true;
    }
}

contract AgenticEscrowTest is Test {
    MockUSDC usdc;
    AgenticEscrow esc;
    address client = makeAddr("client");
    address provider = makeAddr("provider");
    address evaluator = makeAddr("evaluator");
    uint256 constant BUDGET = 100e6; // 100 USDC

    function setUp() public {
        usdc = new MockUSDC();
        esc = new AgenticEscrow(IERC20(address(usdc)));
        usdc.mint(client, BUDGET);
        vm.prank(client);
        usdc.approve(address(esc), BUDGET);
    }

    function _funded() internal returns (uint256 id) {
        vm.startPrank(client);
        id = esc.createJob(provider, evaluator, block.timestamp + 1 days, "report", address(0));
        esc.setBudget(id, BUDGET, "");
        esc.fund(id, BUDGET, "");
        vm.stopPrank();
    }

    function test_CompletePaysProviderInFull() public {
        uint256 id = _funded();
        vm.prank(provider);
        esc.submit(id, keccak256("work"), "");
        vm.prank(evaluator);
        esc.complete(id, bytes32(0), "");
        assertEq(usdc.balanceOf(provider), BUDGET);
        assertEq(usdc.balanceOf(address(esc)), 0);
        assertEq(uint8(esc.getJob(id).status), uint8(AgenticEscrow.JobStatus.Completed));
        assertEq(esc.getJob(id).deliverable, keccak256("work"));
    }

    function test_RejectRefundsClient() public {
        uint256 id = _funded();
        vm.prank(evaluator);
        esc.reject(id, bytes32(0), "");
        assertEq(usdc.balanceOf(client), BUDGET);
        assertEq(usdc.balanceOf(address(esc)), 0);
    }

    function test_AnyoneRefundsAfterExpiry() public {
        uint256 id = _funded();
        vm.prank(provider);
        esc.submit(id, keccak256("work"), "");
        vm.expectRevert(AgenticEscrow.NotExpired.selector);
        esc.claimRefund(id);
        vm.warp(block.timestamp + 1 days);
        esc.claimRefund(id); // called by a stranger (this test contract)
        assertEq(usdc.balanceOf(client), BUDGET);
    }

    function test_ClientCannotPullFundsAfterFunding() public {
        uint256 id = _funded();
        vm.prank(client);
        vm.expectRevert(AgenticEscrow.Unauthorized.selector);
        esc.reject(id, bytes32(0), "");
    }

    function test_OnlyRolesCanAct() public {
        uint256 id = _funded();
        vm.expectRevert(AgenticEscrow.Unauthorized.selector);
        esc.submit(id, bytes32(0), ""); // not the provider
        vm.prank(provider);
        esc.submit(id, bytes32(0), "");
        vm.prank(client);
        vm.expectRevert(AgenticEscrow.Unauthorized.selector);
        esc.complete(id, bytes32(0), ""); // client is not the evaluator
    }

    function test_FundChecksExpectedBudget() public {
        vm.startPrank(client);
        uint256 id = esc.createJob(provider, evaluator, block.timestamp + 1 days, "x", address(0));
        esc.setBudget(id, BUDGET, "");
        vm.expectRevert(AgenticEscrow.BudgetMismatch.selector);
        esc.fund(id, BUDGET - 1, "");
        vm.stopPrank();
    }

    function test_NoDoubleSettlement() public {
        uint256 id = _funded();
        vm.prank(provider);
        esc.submit(id, bytes32(0), "");
        vm.prank(evaluator);
        esc.complete(id, bytes32(0), "");
        vm.warp(block.timestamp + 2 days);
        vm.expectRevert(AgenticEscrow.WrongStatus.selector);
        esc.claimRefund(id);
    }

    function test_RejectsHooksAndBadInputs() public {
        vm.expectRevert(AgenticEscrow.HooksNotSupported.selector);
        esc.createJob(provider, evaluator, block.timestamp + 1, "x", address(1));
        vm.expectRevert(AgenticEscrow.ZeroAddress.selector);
        esc.createJob(provider, address(0), block.timestamp + 1, "x", address(0));
        vm.expectRevert(AgenticEscrow.InvalidExpiry.selector);
        esc.createJob(provider, evaluator, block.timestamp, "x", address(0));
    }

    function testFuzz_ProviderGetsExactlyTheBudget(uint64 amount) public {
        vm.assume(amount > 0);
        usdc.mint(client, amount);
        vm.startPrank(client);
        usdc.approve(address(esc), amount);
        uint256 id = esc.createJob(provider, evaluator, block.timestamp + 1 days, "fuzz", address(0));
        esc.setBudget(id, amount, "");
        esc.fund(id, amount, "");
        vm.stopPrank();
        vm.prank(provider);
        esc.submit(id, bytes32(0), "");
        vm.prank(evaluator);
        esc.complete(id, bytes32(0), "");
        assertEq(usdc.balanceOf(provider), amount);
        assertEq(usdc.balanceOf(address(esc)), 0);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {IERC1271} from "@openzeppelin/contracts/interfaces/IERC1271.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {SICEscrowV04} from "../contracts/SICEscrowV04.sol";
import {TestnetMockUSDC} from "../script/DeployV04BaseSepolia.s.sol";

contract V04ClaimWallet is IERC1271 {
    address internal immutable owner;

    constructor(address owner_) {
        owner = owner_;
    }

    function isValidSignature(bytes32 hash, bytes calldata signature) external view override returns (bytes4) {
        return ECDSA.recover(hash, signature) == owner ? IERC1271.isValidSignature.selector : bytes4(0xffffffff);
    }

    function withdraw(SICEscrowV04 escrow, address to, uint256 amount) external {
        require(msg.sender == owner, "Wallet owner only");
        escrow.claim(to, amount);
    }
}

contract SICEscrowV04ReviewTest is Test {
    uint64 internal constant REVIEW_WINDOW = 3 days;
    bytes32 internal constant SPEC = keccak256("task specification");
    bytes32 internal constant RESULT = keccak256("result artifact");
    bytes32 internal constant REASON = keccak256("dispute evidence");

    TestnetMockUSDC internal usdc;
    SICEscrowV04 internal escrow;
    address internal poster;
    address internal worker;
    uint256 internal workerKey;
    address internal feeRecipient;
    address internal defaultArbiter;
    address internal customArbiter;
    address internal alternate;
    address internal relayer;

    function setUp() public {
        poster = makeAddr("poster");
        (worker, workerKey) = makeAddrAndKey("worker");
        feeRecipient = makeAddr("feeRecipient");
        defaultArbiter = makeAddr("defaultArbiter");
        customArbiter = makeAddr("customArbiter");
        alternate = makeAddr("alternate");
        relayer = makeAddr("relayer");

        usdc = new TestnetMockUSDC();
        escrow = new SICEscrowV04(address(usdc), feeRecipient, defaultArbiter, 50, REVIEW_WINDOW, false);
        usdc.mint(poster, 1_000e6);
        vm.prank(poster);
        usdc.approve(address(escrow), type(uint256).max);
    }

    function test_acceptOneUsdc_creditsAndClaimsExactAmounts() public {
        uint256 taskId = _submitted(1e6, worker, address(0));
        _assertAccounting(1e6, 0);
        vm.prank(poster);
        escrow.acceptTask(taskId);

        assertEq(uint256(escrow.getTask(taskId).status), uint256(SICEscrowV04.Status.Accepted));
        assertEq(escrow.claimable(worker), 995_000);
        assertEq(escrow.claimable(feeRecipient), 5_000);
        assertEq(usdc.balanceOf(worker), 0);
        assertEq(usdc.balanceOf(feeRecipient), 0);
        _assertAccounting(0, 1e6);

        vm.prank(worker);
        escrow.claim(worker, 995_000);
        _assertAccounting(0, 5_000);
        vm.prank(feeRecipient);
        escrow.claim(feeRecipient, 5_000);
        assertEq(usdc.balanceOf(worker), 995_000);
        assertEq(usdc.balanceOf(feeRecipient), 5_000);
        _assertAccounting(0, 0);
    }

    function test_blocklistedFeeRecipient_acceptFinalizeAndResolveStillSettle() public {
        uint256 accepted = _submitted(1e6, worker, address(0));
        uint256 finalized = _submitted(1e6, worker, address(0));
        uint256 disputed = _disputed(1e6, address(0));
        usdc.setBlocked(feeRecipient, true);

        vm.prank(poster);
        escrow.acceptTask(accepted);
        vm.prank(defaultArbiter);
        escrow.resolveDispute(disputed, 5_000);
        _warpPastReview(finalized);
        vm.prank(relayer);
        escrow.finalizeTask(finalized);
        assertEq(uint256(escrow.getTask(accepted).status), uint256(SICEscrowV04.Status.Accepted));
        assertEq(uint256(escrow.getTask(finalized).status), uint256(SICEscrowV04.Status.Accepted));
        assertEq(uint256(escrow.getTask(disputed).status), uint256(SICEscrowV04.Status.Resolved));
        assertEq(escrow.claimable(poster), 500_000);
        assertEq(escrow.claimable(feeRecipient), 12_500);
        _assertAccounting(0, 3e6);

        address nextFeeRecipient = makeAddr("nextFeeRecipient");
        escrow.setFeeRecipient(nextFeeRecipient);
        assertEq(escrow.claimable(feeRecipient), 12_500);
        assertEq(escrow.claimable(nextFeeRecipient), 0);
        uint256 afterRotation = _submitted(1e6, worker, address(0));
        vm.prank(poster);
        escrow.acceptTask(afterRotation);
        assertEq(escrow.claimable(feeRecipient), 12_500);
        assertEq(escrow.claimable(nextFeeRecipient), 5_000);

        vm.prank(worker);
        escrow.claim(worker, 3_482_500);
        assertEq(usdc.balanceOf(worker), 3_482_500);
        vm.expectRevert(abi.encodeWithSelector(TestnetMockUSDC.Blocklisted.selector, feeRecipient));
        vm.prank(feeRecipient);
        escrow.claim(feeRecipient, 12_500);
        assertEq(escrow.claimable(feeRecipient), 12_500);
        vm.prank(feeRecipient);
        escrow.claim(alternate, 12_500);
        assertEq(usdc.balanceOf(alternate), 12_500);
        _assertAccounting(0, 505_000);
    }

    function test_blocklistedWorker_finalizesAfterThreeDaysAndRelaysClaim() public {
        uint256 taskId = _submitted(100e6, worker, address(0));
        vm.expectRevert(SICEscrowV04.ReviewWindowNotElapsed.selector);
        escrow.finalizeTask(taskId);
        _warpPastReview(taskId);
        usdc.setBlocked(worker, true);

        vm.prank(relayer);
        escrow.finalizeTask(taskId);
        assertEq(uint256(escrow.getTask(taskId).status), uint256(SICEscrowV04.Status.Accepted));
        assertEq(escrow.claimable(worker), 99_500_000);
        assertEq(escrow.claimable(feeRecipient), 500_000);

        vm.expectRevert(abi.encodeWithSelector(TestnetMockUSDC.Blocklisted.selector, worker));
        vm.prank(worker);
        escrow.claim(worker, 99_500_000);
        assertEq(escrow.claimable(worker), 99_500_000);
        _assertAccounting(0, 100e6);

        uint64 expiry = uint64(block.timestamp + 1 hours);
        bytes memory signature = _signClaim(workerKey, worker, alternate, 99_500_000, expiry);
        vm.prank(relayer);
        escrow.claimFor(worker, alternate, 99_500_000, expiry, signature);
        assertEq(usdc.balanceOf(alternate), 99_500_000);
        assertEq(usdc.balanceOf(worker), 0);
        assertEq(escrow.claimNonce(worker), 1);
        _assertAccounting(0, 500_000);

        vm.prank(feeRecipient);
        escrow.claim(feeRecipient, 500_000);
        assertEq(usdc.balanceOf(feeRecipient), 500_000);
        _assertAccounting(0, 0);
    }

    function test_claimFor_expiryReplayRecipientAndAmountBinding() public {
        uint256 taskId = _submitted(1e6, worker, address(0));
        vm.prank(poster);
        escrow.acceptTask(taskId);

        uint64 expiredAt = uint64(block.timestamp);
        bytes memory expired = _signClaim(workerKey, worker, alternate, 400_000, expiredAt);
        vm.warp(uint256(expiredAt) + 1);
        vm.expectRevert(SICEscrowV04.ClaimExpired.selector);
        escrow.claimFor(worker, alternate, 400_000, expiredAt, expired);
        assertEq(escrow.claimNonce(worker), 0);

        uint64 expiry = uint64(block.timestamp + 1 hours);
        bytes memory signature = _signClaim(workerKey, worker, alternate, 400_000, expiry);
        vm.expectRevert(SICEscrowV04.BadClaimSignature.selector);
        escrow.claimFor(worker, relayer, 400_000, expiry, signature);
        vm.expectRevert(SICEscrowV04.BadClaimSignature.selector);
        escrow.claimFor(worker, alternate, 400_001, expiry, signature);
        assertEq(escrow.claimNonce(worker), 0);

        vm.warp(expiry);
        vm.prank(relayer);
        escrow.claimFor(worker, alternate, 400_000, expiry, signature);
        vm.expectRevert(SICEscrowV04.BadClaimSignature.selector);
        escrow.claimFor(worker, alternate, 400_000, expiry, signature);
        vm.expectRevert(SICEscrowV04.BadClaimSignature.selector);
        escrow.claimFor(worker, relayer, 400_000, expiry, signature);
        vm.expectRevert(SICEscrowV04.BadClaimSignature.selector);
        escrow.claimFor(worker, alternate, 400_001, expiry, signature);
        assertEq(escrow.claimNonce(worker), 1);
        assertEq(escrow.claimable(worker), 595_000);
        assertEq(usdc.balanceOf(alternate), 400_000);
        _assertAccounting(0, 600_000);
    }

    function test_claimFor_failedTransferRestoresNonceAndCredit() public {
        uint256 taskId = _submitted(1e6, worker, address(0));
        vm.prank(poster);
        escrow.acceptTask(taskId);
        usdc.setBlocked(alternate, true);
        uint64 expiry = uint64(block.timestamp + 1 hours);
        bytes memory signature = _signClaim(workerKey, worker, alternate, 995_000, expiry);

        vm.expectRevert(abi.encodeWithSelector(TestnetMockUSDC.Blocklisted.selector, alternate));
        escrow.claimFor(worker, alternate, 995_000, expiry, signature);
        assertEq(escrow.claimNonce(worker), 0);
        assertEq(escrow.claimable(worker), 995_000);
        _assertAccounting(0, 1e6);

        usdc.setBlocked(alternate, false);
        escrow.claimFor(worker, alternate, 995_000, expiry, signature);
        assertEq(escrow.claimNonce(worker), 1);
        assertEq(usdc.balanceOf(alternate), 995_000);
        _assertAccounting(0, 5_000);
    }

    function test_perTaskArbiter_onlyOverrideCanResolveAndShareSelectsStatus() public {
        uint256 noShare = _disputed(1e6, customArbiter);
        uint256 fullShare = _disputed(1e6, customArbiter);
        uint256 split = _disputed(1e6, customArbiter);
        assertEq(escrow.effectiveArbiter(noShare), customArbiter);
        vm.expectRevert(SICEscrowV04.NotArbiter.selector);
        vm.prank(defaultArbiter);
        escrow.resolveDispute(noShare, 0);

        vm.startPrank(customArbiter);
        escrow.resolveDispute(noShare, 0);
        assertEq(uint256(escrow.getTask(noShare).status), uint256(SICEscrowV04.Status.Refunded));
        assertEq(escrow.claimable(poster), 1e6);
        assertEq(escrow.claimable(worker), 0);
        assertEq(escrow.claimable(feeRecipient), 0);
        escrow.resolveDispute(fullShare, 10_000);
        assertEq(uint256(escrow.getTask(fullShare).status), uint256(SICEscrowV04.Status.Accepted));
        assertEq(escrow.claimable(worker), 995_000);
        assertEq(escrow.claimable(feeRecipient), 5_000);
        escrow.resolveDispute(split, 2_500);
        vm.stopPrank();

        assertEq(uint256(escrow.getTask(split).status), uint256(SICEscrowV04.Status.Resolved));
        assertEq(escrow.claimable(worker), 1_243_750);
        assertEq(escrow.claimable(feeRecipient), 6_250);
        assertEq(escrow.claimable(poster), 1_750_000);
        _assertAccounting(0, 3e6);
    }

    function test_bounty_replacesProposalsAndFinalizesOnlySelectedWorker() public {
        uint256 taskId = _bounty(1e6, customArbiter);
        address firstProposer = makeAddr("firstProposer");
        bytes32 replacement = keccak256("revised artifact");
        vm.expectRevert(SICEscrowV04.BountyMode.selector);
        vm.prank(worker);
        escrow.claimTask(taskId);
        vm.expectRevert(SICEscrowV04.BountyMode.selector);
        vm.prank(poster);
        escrow.assignWorker(taskId, worker);

        vm.prank(firstProposer);
        escrow.submitProposal(taskId, RESULT);
        vm.prank(worker);
        escrow.submitProposal(taskId, RESULT);
        assertEq(escrow.proposalCount(taskId), 2);
        vm.prank(worker);
        escrow.submitProposal(taskId, replacement);
        assertEq(escrow.proposals(taskId, worker), replacement);
        assertEq(escrow.proposals(taskId, firstProposer), RESULT);
        assertEq(escrow.proposalCount(taskId), 2);
        assertEq(escrow.getTask(taskId).worker, address(0));
        _assertAccounting(1e6, 0);

        vm.prank(poster);
        escrow.selectSubmission(taskId, worker);
        SICEscrowV04.Task memory selected = escrow.getTask(taskId);
        assertEq(selected.resultHash, replacement);
        assertEq(selected.submittedAt, block.timestamp);
        SICEscrowV04.Challenge memory challenge = escrow.paymentChallenge(taskId);
        assertTrue(challenge.bounty);
        assertEq(challenge.arbiter, customArbiter);
        assertEq(challenge.worker, worker);
        assertEq(challenge.amount, 1e6);
        assertEq(uint256(challenge.status), uint256(SICEscrowV04.Status.Submitted));

        _warpPastReview(taskId);
        vm.prank(relayer);
        escrow.finalizeTask(taskId);
        assertEq(escrow.claimable(worker), 995_000);
        assertEq(escrow.claimable(firstProposer), 0);
        assertEq(escrow.claimable(poster), 0);
        assertEq(escrow.claimable(feeRecipient), 5_000);
        _assertAccounting(0, 1e6);
    }

    function test_bounty_proposalPreventsCancelAndDeadlineRefundHasNoFee() public {
        uint256 taskId = _bounty(1e6, address(0));
        uint64 deadline = escrow.getTask(taskId).deadline;
        vm.prank(worker);
        escrow.submitProposal(taskId, RESULT);
        vm.expectRevert(SICEscrowV04.ProposalsPending.selector);
        vm.prank(poster);
        escrow.cancelTask(taskId);
        vm.warp(deadline);
        vm.expectRevert(SICEscrowV04.DeadlineNotReached.selector);
        escrow.refundTask(taskId);

        vm.warp(uint256(deadline) + 1);
        vm.prank(relayer);
        escrow.refundTask(taskId);
        assertEq(uint256(escrow.getTask(taskId).status), uint256(SICEscrowV04.Status.Refunded));
        assertEq(escrow.claimable(poster), 1e6);
        assertEq(escrow.claimable(worker), 0);
        assertEq(escrow.claimable(feeRecipient), 0);
        _assertAccounting(0, 1e6);
        vm.prank(poster);
        escrow.claim(poster, 1e6);
        assertEq(usdc.balanceOf(poster), 1_000e6);
        _assertAccounting(0, 0);
    }

    function test_caps_enforce99BpsAnd100Usdc() public {
        assertEq(escrow.MAX_FEE_BPS(), 99);
        assertEq(escrow.ABSOLUTE_MAX_TASK_AMOUNT(), 100e6);
        assertEq(escrow.ABSOLUTE_MAX_TVL(), 1_000e6);
        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.FeeExceedsCap.selector, uint16(100), uint16(99)));
        escrow.setFeeBps(100);
        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.FeeExceedsCap.selector, uint16(100), uint16(99)));
        new SICEscrowV04(address(usdc), feeRecipient, defaultArbiter, 100, REVIEW_WINDOW, false);
        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.TaskCapOutOfRange.selector, 100e6 + 1, 100e6));
        escrow.setMaxTaskAmount(100e6 + 1);
        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.TvlCapOutOfRange.selector, 1_000e6 + 1, 1_000e6));
        escrow.setMaxTotalEscrowed(1_000e6 + 1);
        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.AmountExceedsTaskCap.selector, 100e6 + 1, 100e6));
        vm.prank(poster);
        escrow.postTask(100e6 + 1, _deadline(), SPEC, address(0));

        escrow.setFeeBps(99);
        (uint256 fee, uint256 workerNet) = escrow.quoteFee(100e6);
        assertEq(fee, 990_000);
        assertEq(workerNet, 99_010_000);
        uint256 taskId = _submitted(100e6, worker, address(0));
        escrow.setFeeBps(0);
        (fee, workerNet) = escrow.quoteFee(100e6);
        assertEq(fee, 0);
        assertEq(workerNet, 100e6);
        vm.prank(poster);
        escrow.acceptTask(taskId);
        assertEq(escrow.claimable(feeRecipient), 990_000);
        assertEq(escrow.claimable(worker), 99_010_000);
        _assertAccounting(0, 100e6);
    }

    function test_pause_blocksAllThreePostMethodsAndAllowsExistingTasksAndClaims() public {
        uint256 accepts = _submitted(1e6, worker, address(0));
        uint256 dispute = _disputed(1e6, customArbiter);
        uint256 unclaimedBounty = _bounty(1e6, address(0));
        uint256 selectedBounty = _bounty(1e6, address(0));
        vm.prank(poster);
        uint256 open = escrow.postTask(1e6, _deadline(), SPEC, address(0));
        escrow.setNewTasksPaused(true);
        assertTrue(escrow.newTasksPaused());

        vm.startPrank(poster);
        vm.expectRevert(SICEscrowV04.NewTasksPaused.selector);
        escrow.postTask(1e6, _deadline(), SPEC, address(0));
        vm.expectRevert(SICEscrowV04.NewTasksPaused.selector);
        escrow.postAndAssign(1e6, _deadline(), SPEC, worker, address(0));
        vm.expectRevert(SICEscrowV04.NewTasksPaused.selector);
        escrow.postBounty(1e6, _deadline(), SPEC, address(0));
        escrow.acceptTask(accepts);
        vm.stopPrank();

        vm.startPrank(worker);
        escrow.claimTask(open);
        escrow.submitResult(open, RESULT);
        escrow.submitProposal(selectedBounty, RESULT);
        vm.stopPrank();
        vm.prank(poster);
        escrow.selectSubmission(selectedBounty, worker);
        vm.prank(customArbiter);
        escrow.resolveDispute(dispute, 0);
        _warpPastReview(selectedBounty);
        escrow.finalizeTask(open);
        escrow.finalizeTask(selectedBounty);
        escrow.refundTask(unclaimedBounty);

        vm.prank(worker);
        escrow.claim(worker, 995_000);
        uint64 expiry = uint64(block.timestamp + 1 hours);
        bytes memory signature = _signClaim(workerKey, worker, alternate, 1_990_000, expiry);
        vm.prank(relayer);
        escrow.claimFor(worker, alternate, 1_990_000, expiry, signature);
        assertEq(usdc.balanceOf(worker), 995_000);
        assertEq(usdc.balanceOf(alternate), 1_990_000);
        assertEq(escrow.claimable(poster), 2e6);
        assertEq(escrow.claimable(feeRecipient), 15_000);
        _assertAccounting(0, 2_015_000);
    }

    /// forge-config: default.fuzz.runs = 256
    function testFuzz_disputeRoundingAndLiability(uint256 rawAmount, uint16 rawFeeBps, uint16 rawShareBps) public {
        uint256 amount = bound(rawAmount, 1, 100e6);
        uint16 feeBps = uint16(bound(rawFeeBps, 0, 99));
        uint16 workerShareBps = uint16(bound(rawShareBps, 0, 10_000));
        escrow.setFeeBps(feeBps);
        uint256 taskId = _disputed(amount, address(0));
        _assertAccounting(amount, 0);

        vm.prank(defaultArbiter);
        escrow.resolveDispute(taskId, workerShareBps);
        uint256 workerGross = amount * workerShareBps / 10_000;
        uint256 fee = workerGross * feeBps / 10_000;
        assertEq(escrow.claimable(worker), workerGross - fee);
        assertEq(escrow.claimable(poster), amount - workerGross);
        assertEq(escrow.claimable(feeRecipient), fee);
        _assertAccounting(0, amount);
    }

    function test_review_F1_explicitWorkerArbiterCanOpenAndRefundDisputeImmediately() public {
        uint256 taskId = _submitted(1e6, worker, worker);
        assertEq(escrow.getTask(taskId).worker, worker);
        assertEq(escrow.effectiveArbiter(taskId), worker);
        vm.startPrank(worker);
        escrow.disputeTask(taskId, REASON);
        assertEq(uint256(escrow.getTask(taskId).status), uint256(SICEscrowV04.Status.Disputed));
        escrow.resolveDispute(taskId, 0);
        vm.stopPrank();
        assertEq(uint256(escrow.getTask(taskId).status), uint256(SICEscrowV04.Status.Refunded));
        assertEq(escrow.claimable(poster), 1e6);
        _assertAccounting(0, 1e6);
    }

    function test_review_F1_firstComeAndBountyPermitWorkerArbiterOverlap() public {
        vm.prank(poster);
        uint256 direct = escrow.postTask(1e6, _deadline(), SPEC, worker);
        vm.prank(worker);
        escrow.claimTask(direct);
        assertEq(escrow.getTask(direct).worker, escrow.effectiveArbiter(direct));

        uint256 bounty = _bounty(1e6, worker);
        vm.prank(worker);
        escrow.submitProposal(bounty, RESULT);
        vm.prank(poster);
        escrow.selectSubmission(bounty, worker);
        assertEq(escrow.getTask(bounty).worker, escrow.effectiveArbiter(bounty));
    }

    function test_review_F2_proposalAtDeadlineCanBeSelectedOnlyAtThatTimestamp() public {
        uint256 atDeadline = _bounty(1e6, address(0));
        uint256 afterDeadline = _bounty(1e6, address(0));
        uint64 deadline = escrow.getTask(atDeadline).deadline;
        vm.warp(deadline);
        vm.startPrank(worker);
        escrow.submitProposal(atDeadline, RESULT);
        escrow.submitProposal(afterDeadline, RESULT);
        vm.stopPrank();
        vm.prank(poster);
        escrow.selectSubmission(atDeadline, worker);
        assertEq(escrow.getTask(atDeadline).submittedAt, deadline);

        vm.warp(uint256(deadline) + 1);
        vm.expectRevert(SICEscrowV04.DeadlinePassed.selector);
        vm.prank(poster);
        escrow.selectSubmission(afterDeadline, worker);
        vm.expectRevert(SICEscrowV04.DeadlinePassed.selector);
        vm.prank(worker);
        escrow.submitProposal(afterDeadline, keccak256("late revision"));
        assertEq(escrow.proposals(afterDeadline, worker), RESULT);
    }

    function test_review_F3_configuredCapCountsActiveEscrowWithoutUnclaimedCredits() public {
        uint256 settled = _submitted(100e6, worker, address(0));
        vm.prank(poster);
        escrow.acceptTask(settled);
        vm.prank(poster);
        escrow.postTask(25e6, _deadline(), SPEC, address(0));
        _assertAccounting(25e6, 100e6);

        escrow.setMaxTotalEscrowed(100e6);
        vm.prank(poster);
        escrow.postTask(75e6, _deadline(), SPEC, address(0));
        _assertAccounting(100e6, 100e6);
        assertEq(escrow.maxTotalEscrowed(), 100e6);

        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.AmountExceedsTvlCap.selector, 100e6 + 1, 100e6));
        vm.prank(poster);
        escrow.postTask(1, _deadline(), SPEC, address(0));
    }

    function test_review_F4_unavailableOverrideKeepsDisputedFundsLockedAfterDeadline() public {
        uint256 taskId = _disputed(1e6, customArbiter);
        SICEscrowV04.Task memory task = escrow.getTask(taskId);
        vm.warp(uint256(task.deadline) + 365 days);

        vm.expectRevert(SICEscrowV04.NotArbiter.selector);
        vm.prank(defaultArbiter);
        escrow.resolveDispute(taskId, 0);
        vm.expectRevert(SICEscrowV04.NotArbiter.selector);
        escrow.resolveDispute(taskId, 0);
        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.NotRefundable.selector, SICEscrowV04.Status.Disputed));
        escrow.refundTask(taskId);
        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.InvalidStatus.selector, SICEscrowV04.Status.Disputed));
        escrow.finalizeTask(taskId);
        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.NotCancellable.selector, SICEscrowV04.Status.Disputed));
        vm.prank(poster);
        escrow.cancelTask(taskId);
        assertEq(uint256(escrow.getTask(taskId).status), uint256(SICEscrowV04.Status.Disputed));
        assertEq(escrow.getTask(taskId).amount, 1e6);
        _assertAccounting(1e6, 0);
    }

    function test_review_F5_openBountyProposalCannotBeClearedToRestoreCancellation() public {
        uint256 taskId = _bounty(1e6, address(0));
        uint256 noProposals = _bounty(1e6, address(0));
        vm.prank(poster);
        escrow.cancelTask(noProposals);
        assertEq(uint256(escrow.getTask(noProposals).status), uint256(SICEscrowV04.Status.Cancelled));

        address proposer = makeAddr("unregisteredProposer");
        vm.prank(proposer);
        escrow.submitProposal(taskId, RESULT);
        vm.expectRevert(SICEscrowV04.EmptyHash.selector);
        vm.prank(proposer);
        escrow.submitProposal(taskId, bytes32(0));
        assertEq(escrow.proposals(taskId, proposer), RESULT);
        assertEq(escrow.proposalCount(taskId), 1);
        vm.expectRevert(SICEscrowV04.ProposalsPending.selector);
        vm.prank(poster);
        escrow.cancelTask(taskId);
        _assertAccounting(1e6, 1e6);
    }

    function test_review_F6_eip1271WalletCanClaimDirectlyButCannotRelay() public {
        V04ClaimWallet wallet = new V04ClaimWallet(worker);
        address creditor = address(wallet);
        uint256 taskId = _submitted(1e6, creditor, address(0));
        vm.prank(poster);
        escrow.acceptTask(taskId);
        uint64 expiry = uint64(block.timestamp + 1 hours);
        bytes memory signature = _signClaim(workerKey, creditor, alternate, 995_000, expiry);
        assertEq(
            wallet.isValidSignature(escrow.claimDigest(creditor, alternate, 995_000, expiry), signature),
            IERC1271.isValidSignature.selector
        );
        vm.expectRevert(SICEscrowV04.BadClaimSignature.selector);
        vm.prank(relayer);
        escrow.claimFor(creditor, alternate, 995_000, expiry, signature);
        assertEq(escrow.claimNonce(creditor), 0);
        assertEq(escrow.claimable(creditor), 995_000);

        vm.prank(worker);
        wallet.withdraw(escrow, alternate, 995_000);
        assertEq(usdc.balanceOf(alternate), 995_000);
        _assertAccounting(0, 5_000);
    }

    function test_review_F7_claimDomainKeepsDeploymentChainAndUsesNonDraftVersion() public {
        uint256 deploymentChainId = block.chainid;
        uint256 otherChainId = deploymentChainId == 84532 ? 31337 : 84532;
        bytes32 expected = _domain(deploymentChainId, "0.4.0");
        assertEq(escrow.DOMAIN_SEPARATOR(), expected);
        assertEq(escrow.VERSION(), "SICEscrow-0.4.0-draft");
        assertNotEq(expected, _domain(deploymentChainId, escrow.VERSION()));
        assertNotEq(expected, _domain(deploymentChainId, "0.4.0-draft"));

        uint256 taskId = _bounty(1e6, address(0));
        uint64 expiry = uint64(block.timestamp + 1 hours);
        bytes32 beforeChange = escrow.claimDigest(worker, alternate, 1e6, expiry);
        vm.chainId(otherChainId);
        assertEq(escrow.DOMAIN_SEPARATOR(), expected);
        assertNotEq(escrow.DOMAIN_SEPARATOR(), _domain(otherChainId, "0.4.0"));
        assertEq(escrow.claimDigest(worker, alternate, 1e6, expiry), beforeChange);
        assertEq(escrow.paymentChallenge(taskId).chainId, otherChainId);
    }

    function test_review_F8_terminalViewsEraseAmountForEachClosePath() public {
        uint256 settled = _submitted(1e6, worker, address(0));
        uint256 finalized = _submitted(1e6, worker, address(0));
        uint256 resolved = _disputed(1e6, customArbiter);
        uint256 cancelled = _bounty(1e6, address(0));
        uint256 refunded = _bounty(1e6, address(0));
        assertEq(escrow.getTask(settled).amount, 1e6);
        assertEq(escrow.paymentChallenge(settled).amount, 1e6);
        (uint256 net, uint256 fee, uint256 refund) = escrow.previewRelease(settled);
        assertEq(net, 995_000);
        assertEq(fee, 5_000);
        assertEq(refund, 0);

        vm.startPrank(poster);
        escrow.acceptTask(settled);
        escrow.cancelTask(cancelled);
        vm.stopPrank();
        vm.prank(customArbiter);
        escrow.resolveDispute(resolved, 5_000);
        _warpPastReview(finalized);
        escrow.finalizeTask(finalized);
        vm.warp(uint256(escrow.getTask(refunded).deadline) + 1);
        escrow.refundTask(refunded);

        _assertTerminalViews(settled, SICEscrowV04.Status.Accepted);
        _assertTerminalViews(finalized, SICEscrowV04.Status.Accepted);
        _assertTerminalViews(resolved, SICEscrowV04.Status.Resolved);
        _assertTerminalViews(cancelled, SICEscrowV04.Status.Cancelled);
        _assertTerminalViews(refunded, SICEscrowV04.Status.Refunded);
        _assertAccounting(0, 5e6);
    }

    function test_review_F9_positiveShareRoundingToZeroUsesRefundedStatus() public {
        uint256 taskId = _disputed(1, address(0));
        vm.prank(defaultArbiter);
        escrow.resolveDispute(taskId, 9_999);
        assertEq(uint256(escrow.getTask(taskId).status), uint256(SICEscrowV04.Status.Refunded));
        assertEq(escrow.claimable(poster), 1);
        assertEq(escrow.claimable(worker), 0);
        assertEq(escrow.claimable(feeRecipient), 0);
        _assertAccounting(0, 1);
    }

    function test_review_F10_paymentChallengeReturnsResolvedDefaultArbiter() public {
        uint256 taskId = _bounty(1e6, address(0));
        SICEscrowV04.Task memory task = escrow.getTask(taskId);
        SICEscrowV04.Challenge memory challenge = escrow.paymentChallenge(taskId);
        assertEq(task.taskArbiter, address(0));
        assertEq(challenge.arbiter, defaultArbiter);
        assertEq(challenge.worker, address(0));
        assertEq(challenge.poster, poster);
        assertEq(challenge.chainId, block.chainid);
        assertEq(challenge.escrow, address(escrow));
        assertEq(challenge.asset, address(usdc));
        assertEq(challenge.taskId, taskId);
        assertEq(challenge.specHash, SPEC);
        assertEq(challenge.deadline, task.deadline);
    }

    function _submitted(uint256 amount, address taskWorker, address taskArbiter) internal returns (uint256 taskId) {
        vm.prank(poster);
        taskId = escrow.postAndAssign(amount, _deadline(), SPEC, taskWorker, taskArbiter);
        vm.prank(taskWorker);
        escrow.submitResult(taskId, RESULT);
    }

    function _disputed(uint256 amount, address taskArbiter) internal returns (uint256 taskId) {
        taskId = _submitted(amount, worker, taskArbiter);
        vm.prank(poster);
        escrow.disputeTask(taskId, REASON);
    }

    function _bounty(uint256 amount, address taskArbiter) internal returns (uint256 taskId) {
        vm.prank(poster);
        taskId = escrow.postBounty(amount, _deadline(), SPEC, taskArbiter);
    }

    function _deadline() internal view returns (uint64) {
        return uint64(block.timestamp + 1 days);
    }

    function _warpPastReview(uint256 taskId) internal {
        vm.warp(uint256(escrow.getTask(taskId).submittedAt) + REVIEW_WINDOW + 1);
    }

    function _signClaim(uint256 key, address creditor, address to, uint256 amount, uint64 expiry)
        internal
        view
        returns (bytes memory)
    {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, escrow.claimDigest(creditor, to, amount, expiry));
        return abi.encodePacked(r, s, v);
    }

    function _domain(uint256 chainId, string memory version) internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("SICEscrow"),
                keccak256(bytes(version)),
                chainId,
                address(escrow)
            )
        );
    }

    function _assertAccounting(uint256 active, uint256 credited) internal view {
        assertEq(escrow.totalEscrowed(), active);
        assertEq(escrow.claimableTotal(), credited);
        assertEq(usdc.balanceOf(address(escrow)), active + credited);
    }

    function _assertTerminalViews(uint256 taskId, SICEscrowV04.Status status) internal view {
        SICEscrowV04.Task memory task = escrow.getTask(taskId);
        SICEscrowV04.Challenge memory challenge = escrow.paymentChallenge(taskId);
        assertEq(task.amount, 0);
        assertEq(challenge.amount, 0);
        assertEq(uint256(task.status), uint256(status));
        assertEq(uint256(challenge.status), uint256(status));
        (uint256 net, uint256 fee, uint256 refund) = escrow.previewRelease(taskId);
        assertEq(net, 0);
        assertEq(fee, 0);
        assertEq(refund, 0);
    }
}

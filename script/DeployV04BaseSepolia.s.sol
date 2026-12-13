// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {SICEscrowV04} from "../contracts/SICEscrowV04.sol";

/// @notice Six-decimal test token with an owner-controlled transfer blocklist.
contract TestnetMockUSDC is ERC20, Ownable {
    error Blocklisted(address account);

    mapping(address => bool) public blocked;

    constructor() ERC20("SIC Testnet Mock USDC", "tUSDC") Ownable(msg.sender) {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external onlyOwner {
        _mint(to, amount);
    }

    function setBlocked(address account, bool value) external onlyOwner {
        blocked[account] = value;
    }

    function _update(address from, address to, uint256 amount) internal override {
        if (blocked[from]) revert Blocklisted(from);
        if (blocked[to]) revert Blocklisted(to);
        super._update(from, to, amount);
    }
}

contract DeployV04BaseSepolia is Script {
    error UnsupportedChain(uint256 chainId);
    error BaseMainnetUSDC();
    error TokenOverrideUnsupported(address supplied);
    error InsufficientTopUpBalance(address recipient, uint256 available, uint256 required);
    error NativeTopUpFailed(address recipient);

    address internal constant BASE_MAINNET_USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    uint64 internal constant CANONICAL_REVIEW = 3 days;
    uint64 internal constant COMPANION_REVIEW = 60 seconds;
    uint256 internal constant MIN_SIGNER_BALANCE = 0.00015 ether;
    uint256 internal constant ETH_TOP_UP = 0.00025 ether;
    uint256 internal constant BOUNTY_AMOUNT = 1e6;
    uint256 internal constant DISPUTE_AMOUNT = 100e6;
    uint256 internal constant REFUND_AMOUNT = 2e6;
    uint256 internal constant FINALIZE_AMOUNT = 100e6;
    bytes32 internal constant REFUND_SPEC = keccak256("v0.4 lifecycle deadline refund");
    bytes32 internal constant FINALIZE_SPEC = keccak256("v0.4 lifecycle delayed finalization");
    bytes32 internal constant FINALIZE_RESULT = keccak256("delayed finalization result");

    struct Actors {
        uint256 posterKey;
        uint256 workerKey;
        uint256 taskArbiterKey;
        uint256 feeKey;
        address poster;
        address worker;
        address taskArbiter;
        address feeRecipient;
    }

    /// @notice Deploy an empty escrow and its dedicated mock token.
    function run() external returns (TestnetMockUSDC usdc, SICEscrowV04 escrow) {
        _checkNetwork();
        return _deploy(vm.envUint("PRIVATE_KEY"), vm.envAddress("FEE_RECIPIENT"), vm.envAddress("ARBITER"));
    }

    /// @notice Phase 1. Deploy, run the immediate flows and stage both timed fixtures.
    function runAllFlows() external {
        _checkNetwork();
        Actors memory roles = _loadActors();
        _topUp(roles.posterKey, roles.poster, roles.worker);
        _topUp(roles.posterKey, roles.poster, roles.taskArbiter);
        _topUp(roles.posterKey, roles.poster, roles.feeRecipient);

        // The fee recipient is also the deployment arbiter. The disputed task uses a separate override.
        (TestnetMockUSDC usdc, SICEscrowV04 escrow) = _deploy(roles.posterKey, roles.feeRecipient, roles.feeRecipient);
        uint256 funding = BOUNTY_AMOUNT + DISPUTE_AMOUNT + REFUND_AMOUNT;
        vm.startBroadcast(roles.posterKey);
        usdc.mint(roles.poster, funding + FINALIZE_AMOUNT);
        usdc.approve(address(escrow), funding);
        vm.stopBroadcast();

        _bountyAndAccept(usdc, escrow, roles);
        _disputeAndRecover(usdc, escrow, roles);
        _openFinalize(usdc, roles);
        _openRefund(escrow, roles);
    }

    /// @notice Phase 2. After both on-chain time gates, settle and claim from the staged fixtures.
    function finishFlows(address canonicalEscrow, uint256 refundTaskId, address finalizeEscrow, uint256 finalizeTaskId)
        external
    {
        _checkNetwork();
        Actors memory roles = _loadActors();
        SICEscrowV04 canonical = SICEscrowV04(payable(canonicalEscrow));
        SICEscrowV04 companion = SICEscrowV04(payable(finalizeEscrow));
        TestnetMockUSDC usdc = TestnetMockUSDC(address(canonical.usdc()));
        if (address(usdc) == BASE_MAINNET_USDC || address(companion.usdc()) == BASE_MAINNET_USDC) {
            revert BaseMainnetUSDC();
        }
        require(
            !canonical.mainnetEnabled() && !companion.mainnetEnabled() && canonical.owner() == roles.poster
                && companion.owner() == roles.poster && usdc.owner() == roles.poster
                && address(companion.usdc()) == address(usdc) && canonical.reviewWindow() == CANONICAL_REVIEW
                && companion.reviewWindow() == COMPANION_REVIEW,
            "Unexpected lifecycle deployments"
        );

        SICEscrowV04.Task memory refund = canonical.getTask(refundTaskId);
        require(
            refund.poster == roles.poster && refund.bounty && refund.specHash == REFUND_SPEC
                && canonical.proposalCount(refundTaskId) >= 1,
            "Unexpected refund fixture"
        );
        require(block.timestamp > refund.deadline, "Refund deadline has not elapsed");

        SICEscrowV04.Task memory task = companion.getTask(finalizeTaskId);
        require(
            task.poster == roles.poster && task.worker == roles.worker && !task.bounty && task.specHash == FINALIZE_SPEC
                && task.resultHash == FINALIZE_RESULT,
            "Unexpected finalize fixture"
        );
        require(
            block.timestamp >= uint256(task.submittedAt) + companion.reviewWindow(), "Review window has not elapsed"
        );

        _finishFinalize(usdc, companion, roles, finalizeTaskId, task);
        _finishRefund(usdc, canonical, roles, refundTaskId, refund);
        console2.log("LIFECYCLE_COMPLETE", refundTaskId);
    }

    function _loadActors() internal view returns (Actors memory roles) {
        roles.posterKey = vm.envUint("PRIVATE_KEY");
        roles.workerKey = vm.envUint("V04_WORKER_KEY");
        roles.taskArbiterKey = vm.envUint("V04_TASK_ARBITER_KEY");
        roles.feeKey = vm.envUint("V04_FEE_RECIPIENT_KEY");
        roles.poster = vm.addr(roles.posterKey);
        roles.worker = vm.addr(roles.workerKey);
        roles.taskArbiter = vm.addr(roles.taskArbiterKey);
        roles.feeRecipient = vm.addr(roles.feeKey);
        require(
            roles.poster != roles.worker && roles.poster != roles.taskArbiter && roles.poster != roles.feeRecipient
                && roles.worker != roles.taskArbiter && roles.worker != roles.feeRecipient
                && roles.taskArbiter != roles.feeRecipient,
            "Lifecycle requires four distinct accounts"
        );
    }

    function _topUp(uint256 deployerKey, address deployer, address recipient) internal {
        if (recipient.balance >= MIN_SIGNER_BALANCE) return;
        if (deployer.balance < ETH_TOP_UP) revert InsufficientTopUpBalance(recipient, deployer.balance, ETH_TOP_UP);
        vm.broadcast(deployerKey);
        (bool sent,) = payable(recipient).call{value: ETH_TOP_UP}("");
        if (!sent) revert NativeTopUpFailed(recipient);
    }

    function _checkNetwork() internal view {
        if (block.chainid != 84532 && block.chainid != 31337) revert UnsupportedChain(block.chainid);
        address supplied = vm.envOr("USDC_ADDRESS", address(0));
        if (supplied == BASE_MAINNET_USDC) revert BaseMainnetUSDC();
        if (supplied != address(0)) revert TokenOverrideUnsupported(supplied);
    }

    function _deploy(uint256 deployerKey, address feeRecipient, address arbiter)
        internal
        returns (TestnetMockUSDC usdc, SICEscrowV04 escrow)
    {
        vm.startBroadcast(deployerKey);
        usdc = new TestnetMockUSDC();
        escrow = new SICEscrowV04(address(usdc), feeRecipient, arbiter, 50, CANONICAL_REVIEW, false);
        vm.stopBroadcast();
        console2.log("CHAIN_ID", block.chainid);
        console2.log("USDC", address(usdc));
        console2.log("ESCROW", address(escrow));
    }

    function _bountyAndAccept(TestnetMockUSDC usdc, SICEscrowV04 escrow, Actors memory roles) internal {
        bytes32 selectedResult = keccak256("selected proposal");
        vm.broadcast(roles.posterKey);
        uint256 taskId =
            escrow.postBounty(BOUNTY_AMOUNT, uint64(block.timestamp + 1 days), keccak256("bounty"), address(0));
        vm.broadcast(roles.taskArbiterKey);
        escrow.submitProposal(taskId, keccak256("first proposal"));
        vm.broadcast(roles.workerKey);
        escrow.submitProposal(taskId, selectedResult);
        vm.startBroadcast(roles.posterKey);
        escrow.selectSubmission(taskId, roles.worker);
        escrow.acceptTask(taskId);
        vm.stopBroadcast();
        SICEscrowV04.Task memory task = escrow.getTask(taskId);
        require(
            task.status == SICEscrowV04.Status.Accepted && task.worker == roles.worker
                && task.resultHash == selectedResult && escrow.proposalCount(taskId) >= 2
                && escrow.claimable(roles.taskArbiter) == 0 && escrow.claimable(roles.worker) == 995_000
                && escrow.claimable(roles.feeRecipient) == 5_000,
            "Bounty acceptance mismatch"
        );
        vm.broadcast(roles.workerKey);
        escrow.claim(roles.worker, 995_000);
        require(usdc.balanceOf(roles.worker) == 995_000, "Direct claim mismatch");
    }

    function _disputeAndRecover(TestnetMockUSDC usdc, SICEscrowV04 escrow, Actors memory roles) internal {
        vm.broadcast(roles.posterKey);
        uint256 taskId = escrow.postAndAssign(
            DISPUTE_AMOUNT, uint64(block.timestamp + 1 days), keccak256("direct hire"), roles.worker, roles.taskArbiter
        );
        vm.broadcast(roles.workerKey);
        escrow.submitResult(taskId, keccak256("direct hire result"));
        vm.startBroadcast(roles.posterKey);
        escrow.disputeTask(taskId, keccak256("review discrepancy"));
        usdc.setBlocked(roles.worker, true);
        usdc.setBlocked(roles.feeRecipient, true);
        vm.stopBroadcast();
        require(escrow.effectiveArbiter(taskId) == roles.taskArbiter, "Unexpected task arbiter");
        vm.broadcast(roles.taskArbiterKey);
        escrow.resolveDispute(taskId, 10_000);
        require(escrow.getTask(taskId).status == SICEscrowV04.Status.Accepted, "Dispute settlement mismatch");

        _relayWorkerClaim(escrow, roles, 99_500_000);
        vm.broadcast(roles.feeKey);
        escrow.claim(roles.taskArbiter, 505_000);
        require(
            usdc.blocked(roles.worker) && usdc.blocked(roles.feeRecipient) && escrow.claimNonce(roles.worker) == 1
                && usdc.balanceOf(roles.poster) == REFUND_AMOUNT + FINALIZE_AMOUNT + 99_500_000
                && usdc.balanceOf(roles.taskArbiter) == 505_000 && escrow.claimableTotal() == 0
                && escrow.totalEscrowed() == 0 && usdc.balanceOf(address(escrow)) == 0,
            "Blocklisted payout recovery mismatch"
        );
        vm.broadcast(roles.posterKey);
        usdc.setBlocked(roles.worker, false);
    }

    function _openFinalize(TestnetMockUSDC usdc, Actors memory roles) internal {
        vm.startBroadcast(roles.posterKey);
        SICEscrowV04 companion =
            new SICEscrowV04(address(usdc), roles.feeRecipient, roles.feeRecipient, 50, COMPANION_REVIEW, false);
        usdc.approve(address(companion), FINALIZE_AMOUNT);
        uint256 taskId = companion.postAndAssign(
            FINALIZE_AMOUNT, uint64(block.timestamp + 1 days), FINALIZE_SPEC, roles.worker, address(0)
        );
        vm.stopBroadcast();
        vm.broadcast(roles.workerKey);
        companion.submitResult(taskId, FINALIZE_RESULT);
        require(companion.getTask(taskId).status == SICEscrowV04.Status.Submitted, "Finalize fixture mismatch");
        console2.log("FINALIZE_ESCROW", address(companion));
        console2.log("FINALIZE_TASK_ID", taskId);
    }

    function _relayWorkerClaim(SICEscrowV04 escrow, Actors memory roles, uint256 amount) internal {
        uint64 expiry = uint64(block.timestamp + 1 days);
        bytes32 digest = escrow.claimDigest(roles.worker, roles.poster, amount, expiry);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(roles.workerKey, digest);
        vm.broadcast(roles.posterKey);
        escrow.claimFor(roles.worker, roles.poster, amount, expiry, abi.encodePacked(r, s, v));
    }

    function _openRefund(SICEscrowV04 escrow, Actors memory roles) internal {
        uint64 deadline = uint64(block.timestamp + 10 minutes);
        vm.broadcast(roles.posterKey);
        uint256 taskId = escrow.postBounty(REFUND_AMOUNT, deadline, REFUND_SPEC, address(0));
        vm.broadcast(roles.taskArbiterKey);
        escrow.submitProposal(taskId, keccak256("unselected proposal"));
        require(escrow.totalEscrowed() == REFUND_AMOUNT && escrow.proposalCount(taskId) >= 1, "Refund fixture mismatch");
        console2.log("REFUND_TASK_ID", taskId);
        console2.log("REFUND_DEADLINE", uint256(deadline));
    }

    function _finishFinalize(
        TestnetMockUSDC usdc,
        SICEscrowV04 escrow,
        Actors memory roles,
        uint256 taskId,
        SICEscrowV04.Task memory task
    ) internal {
        require(
            task.status == SICEscrowV04.Status.Submitted || task.status == SICEscrowV04.Status.Accepted,
            "Unexpected finalize state"
        );
        if (!usdc.blocked(roles.worker)) {
            vm.broadcast(roles.posterKey);
            usdc.setBlocked(roles.worker, true);
        }
        if (task.status == SICEscrowV04.Status.Submitted) {
            require(task.amount == FINALIZE_AMOUNT, "Unexpected finalize amount");
            vm.broadcast(roles.posterKey);
            escrow.finalizeTask(taskId);
        }
        require(escrow.getTask(taskId).status == SICEscrowV04.Status.Accepted, "Finalize status mismatch");

        uint256 workerCredit = escrow.claimable(roles.worker);
        if (workerCredit != 0) {
            require(workerCredit == 99_500_000, "Finalize worker credit mismatch");
            // Simulate the rejected transfer. Only the successful recovery is broadcast.
            vm.prank(roles.worker);
            try escrow.claim(roles.worker, workerCredit) {
                revert("Blocklisted self-claim unexpectedly succeeded");
            } catch (bytes memory reason) {
                require(
                    keccak256(reason)
                        == keccak256(abi.encodeWithSelector(TestnetMockUSDC.Blocklisted.selector, roles.worker)),
                    "Unexpected self-claim revert"
                );
            }
            uint256 balanceBefore = usdc.balanceOf(roles.poster);
            _relayWorkerClaim(escrow, roles, workerCredit);
            require(usdc.balanceOf(roles.poster) == balanceBefore + workerCredit, "Finalize worker transfer mismatch");
        }
        require(escrow.claimNonce(roles.worker) == 1, "Finalize relay nonce mismatch");

        uint256 feeCredit = escrow.claimable(roles.feeRecipient);
        if (feeCredit != 0) {
            require(feeCredit == 500_000, "Finalize fee credit mismatch");
            uint256 balanceBefore = usdc.balanceOf(roles.taskArbiter);
            vm.broadcast(roles.feeKey);
            escrow.claim(roles.taskArbiter, feeCredit);
            require(usdc.balanceOf(roles.taskArbiter) == balanceBefore + feeCredit, "Finalize fee transfer mismatch");
        }
        _assertEmpty(usdc, escrow);
    }

    function _finishRefund(
        TestnetMockUSDC usdc,
        SICEscrowV04 escrow,
        Actors memory roles,
        uint256 taskId,
        SICEscrowV04.Task memory task
    ) internal {
        if (task.status == SICEscrowV04.Status.Open) {
            require(task.amount == REFUND_AMOUNT && escrow.claimable(roles.poster) == 0, "Unexpected open refund state");
            vm.broadcast(roles.posterKey);
            escrow.refundTask(taskId);
        }
        require(escrow.getTask(taskId).status == SICEscrowV04.Status.Refunded, "Refund status mismatch");
        uint256 credit = escrow.claimable(roles.poster);
        if (credit != 0) {
            require(credit == REFUND_AMOUNT, "Refund credit mismatch");
            uint256 balanceBefore = usdc.balanceOf(roles.poster);
            vm.broadcast(roles.posterKey);
            escrow.claim(roles.poster, credit);
            require(usdc.balanceOf(roles.poster) == balanceBefore + REFUND_AMOUNT, "Refund transfer mismatch");
        }
        _assertEmpty(usdc, escrow);
    }

    function _assertEmpty(TestnetMockUSDC usdc, SICEscrowV04 escrow) internal view {
        require(
            escrow.totalEscrowed() == 0 && escrow.claimableTotal() == 0 && usdc.balanceOf(address(escrow)) == 0,
            "Lifecycle liability remains"
        );
    }
}

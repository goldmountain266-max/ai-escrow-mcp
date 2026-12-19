// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title AgenticEscrow
/// @notice Minimal, immutable implementation of ERC-8183 (Agentic Commerce).
///         A client escrows an ERC-20 budget, a provider submits work, and one evaluator
///         completes the job (provider is paid) or rejects it (client is refunded).
///         After `expiredAt`, anyone can refund the client.
/// @dev No owner, no upgrades, no hooks, no fees. Nobody can change the rules after
///      deployment. Spec: https://eips.ethereum.org/EIPS/eip-8183
interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

contract AgenticEscrow {
    enum JobStatus { Open, Funded, Submitted, Completed, Rejected, Expired }

    struct Job {
        uint256 id;
        address client;
        address provider;
        address evaluator;
        string description;
        uint256 budget;
        uint256 expiredAt;
        JobStatus status;
        address hook; // always address(0): hooks are not supported
        bytes32 deliverable;
    }

    IERC20 public immutable PAYMENT_TOKEN;

    uint256 public jobCounter;
    mapping(uint256 => Job) private _jobs;
    uint256 private _lock = 1;

    event JobCreated(uint256 indexed jobId, address indexed client, address indexed provider, address evaluator, uint256 expiredAt, address hook);
    event ProviderSet(uint256 indexed jobId, address indexed provider);
    event BudgetSet(uint256 indexed jobId, uint256 amount);
    event JobFunded(uint256 indexed jobId, address indexed client, uint256 amount);
    event JobSubmitted(uint256 indexed jobId, address indexed provider, bytes32 deliverable);
    event JobCompleted(uint256 indexed jobId, address indexed evaluator, bytes32 reason);
    event JobRejected(uint256 indexed jobId, address indexed rejector, bytes32 reason);
    event JobExpired(uint256 indexed jobId);
    event PaymentReleased(uint256 indexed jobId, address indexed provider, uint256 amount);
    event Refunded(uint256 indexed jobId, address indexed client, uint256 amount);

    error InvalidJob();
    error WrongStatus();
    error Unauthorized();
    error ZeroAddress();
    error InvalidToken();
    error InvalidExpiry();
    error HooksNotSupported();
    error ProviderNotSet();
    error ProviderAlreadySet();
    error BudgetMismatch();
    error NotExpired();
    error TransferFailed();
    error Reentrancy();

    modifier nonReentrant() {
        if (_lock != 1) revert Reentrancy();
        _lock = 2;
        _;
        _lock = 1;
    }

    constructor(IERC20 token) {
        if (address(token).code.length == 0) revert InvalidToken();
        PAYMENT_TOKEN = token;
    }

    function createJob(address provider, address evaluator, uint256 expiredAt, string calldata description, address hook)
        external
        returns (uint256 jobId)
    {
        if (evaluator == address(0)) revert ZeroAddress();
        if (expiredAt <= block.timestamp) revert InvalidExpiry();
        if (hook != address(0)) revert HooksNotSupported();
        jobId = ++jobCounter;
        Job storage j = _jobs[jobId];
        j.id = jobId;
        j.client = msg.sender;
        j.provider = provider;
        j.evaluator = evaluator;
        j.description = description;
        j.expiredAt = expiredAt;
        emit JobCreated(jobId, msg.sender, provider, evaluator, expiredAt, address(0));
    }

    function setProvider(uint256 jobId, address provider, bytes calldata) external {
        Job storage j = _job(jobId);
        if (j.status != JobStatus.Open) revert WrongStatus();
        if (msg.sender != j.client) revert Unauthorized();
        if (j.provider != address(0)) revert ProviderAlreadySet();
        if (provider == address(0)) revert ZeroAddress();
        j.provider = provider;
        emit ProviderSet(jobId, provider);
    }

    function setBudget(uint256 jobId, uint256 amount, bytes calldata) external {
        Job storage j = _job(jobId);
        if (j.status != JobStatus.Open) revert WrongStatus();
        if (msg.sender != j.client && msg.sender != j.provider) revert Unauthorized();
        j.budget = amount;
        emit BudgetSet(jobId, amount);
    }

    function fund(uint256 jobId, uint256 expectedBudget, bytes calldata) external nonReentrant {
        Job storage j = _job(jobId);
        if (j.status != JobStatus.Open) revert WrongStatus();
        if (msg.sender != j.client) revert Unauthorized();
        if (j.provider == address(0)) revert ProviderNotSet();
        if (j.budget == 0 || j.budget != expectedBudget) revert BudgetMismatch();
        if (block.timestamp >= j.expiredAt) revert InvalidExpiry();
        j.status = JobStatus.Funded;
        _call(abi.encodeCall(IERC20.transferFrom, (msg.sender, address(this), j.budget)));
        emit JobFunded(jobId, msg.sender, j.budget);
    }

    function submit(uint256 jobId, bytes32 deliverable, bytes calldata) external {
        Job storage j = _job(jobId);
        if (j.status != JobStatus.Funded) revert WrongStatus();
        if (msg.sender != j.provider) revert Unauthorized();
        j.status = JobStatus.Submitted;
        j.deliverable = deliverable;
        emit JobSubmitted(jobId, msg.sender, deliverable);
    }

    function complete(uint256 jobId, bytes32 reason, bytes calldata) external nonReentrant {
        Job storage j = _job(jobId);
        if (j.status != JobStatus.Submitted) revert WrongStatus();
        if (msg.sender != j.evaluator) revert Unauthorized();
        j.status = JobStatus.Completed;
        _call(abi.encodeCall(IERC20.transfer, (j.provider, j.budget)));
        emit JobCompleted(jobId, msg.sender, reason);
        emit PaymentReleased(jobId, j.provider, j.budget);
    }

    function reject(uint256 jobId, bytes32 reason, bytes calldata) external nonReentrant {
        Job storage j = _job(jobId);
        JobStatus s = j.status;
        if (s == JobStatus.Open) {
            if (msg.sender != j.client) revert Unauthorized();
        } else if (s == JobStatus.Funded || s == JobStatus.Submitted) {
            if (msg.sender != j.evaluator) revert Unauthorized();
        } else {
            revert WrongStatus();
        }
        j.status = JobStatus.Rejected;
        if (s != JobStatus.Open) _refund(jobId, j);
        emit JobRejected(jobId, msg.sender, reason);
    }

    function claimRefund(uint256 jobId) external nonReentrant {
        Job storage j = _job(jobId);
        if (j.status != JobStatus.Funded && j.status != JobStatus.Submitted) revert WrongStatus();
        if (block.timestamp < j.expiredAt) revert NotExpired();
        j.status = JobStatus.Expired;
        _refund(jobId, j);
        emit JobExpired(jobId);
    }

    function getJob(uint256 jobId) external view returns (Job memory) {
        return _jobs[jobId];
    }

    function _job(uint256 jobId) private view returns (Job storage j) {
        j = _jobs[jobId];
        if (j.id == 0) revert InvalidJob();
    }

    function _refund(uint256 jobId, Job storage j) private {
        _call(abi.encodeCall(IERC20.transfer, (j.client, j.budget)));
        emit Refunded(jobId, j.client, j.budget);
    }

    /// @dev SafeERC20-equivalent: accepts tokens that return true or return nothing.
    function _call(bytes memory data) private {
        (bool ok, bytes memory ret) = address(PAYMENT_TOKEN).call(data);
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert TransferFailed();
    }
}

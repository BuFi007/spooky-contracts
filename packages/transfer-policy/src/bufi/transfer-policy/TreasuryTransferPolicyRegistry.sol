// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title TreasuryTransferPolicyRegistry
/// @notice Non-custodial, independently treasury-administered transfer authorization registry.
/// @dev No owner, proxy, fund-handling functions, or external calls except bounded signature staticcalls.
/// Commitments must be salted off-chain; never submit sensitive identifiers as commitments or signatures.
/// Amounts are used only during verification and are never stored or emitted. Calldata remains public.
/// Consumption is permissionless: a valid signed intent is a bearer authorization, not proof of settlement.
contract TreasuryTransferPolicyRegistry is EIP712, ReentrancyGuard {
    /// @notice Finite, separately signed treasury administration operations.
    enum AdminAction {
        ConfigurePolicy,
        SetEnabled,
        SetRouteCommitment,
        SyncSignerWeights,
        PauseTransfers,
        BumpPolicyEpoch
    }

    /// @notice Current policy and contract-maintained signer count and revocation epoch.
    struct TransferPolicy {
        bool enabled;
        bool allowSoloSingleSigner;
        bool nonUsdRequiresDualApproval;
        uint8 singleMinSigners;
        uint8 dualMinSigners;
        uint32 singleMinWeight;
        uint32 dualMinWeight;
        uint32 activeSignerCount;
        uint64 maxIntentTtlSeconds;
        uint256 dualApprovalThresholdUsdCents;
        uint256 policyEpoch;
    }

    /// @notice Treasury signature envelope; enums are encoded as uint8 in EIP-712.
    struct PolicyAdminAuthorization {
        address treasuryAccount;
        AdminAction action;
        bytes32 paramsHash;
        uint256 policyEpoch;
        bytes32 nonce;
        uint64 deadline;
    }

    /// @notice Caller-configurable policy fields, excluding signer count and epoch.
    struct PolicyConfigInput {
        bool enabled;
        bool allowSoloSingleSigner;
        bool nonUsdRequiresDualApproval;
        uint8 singleMinSigners;
        uint8 dualMinSigners;
        uint32 singleMinWeight;
        uint32 dualMinWeight;
        uint64 maxIntentTtlSeconds;
        uint256 dualApprovalThresholdUsdCents;
    }

    /// @notice Positive weights add/update a signer; zero removes a signer.
    struct SignerWeightUpdate {
        address signer;
        uint32 weight;
    }

    /// @notice Public transfer authorization metadata, containing only opaque commitments and policy inputs.
    struct TransferIntent {
        address treasuryAccount;
        bytes32 routeCommitment;
        bytes32 payloadCommitment;
        uint256 amountUsdCents;
        bool isNonUsd;
        uint256 policyEpoch;
        bytes32 intentNonce;
        uint64 deadline;
    }

    /// @notice Signature by a registered EOA or ERC-1271 signer over the transfer digest.
    struct SignerApproval {
        address signer;
        bytes signature;
    }

    /// @notice EIP-712 transfer type; the digest is also the replay-protection key.
    bytes32 public constant TRANSFER_INTENT_TYPEHASH = keccak256(
        "TransferIntent(address treasuryAccount,bytes32 routeCommitment,bytes32 payloadCommitment,uint256 amountUsdCents,bool isNonUsd,uint256 policyEpoch,bytes32 intentNonce,uint64 deadline)"
    );
    /// @notice EIP-712 treasury administration type.
    bytes32 public constant POLICY_ADMIN_AUTHORIZATION_TYPEHASH = keccak256(
        "PolicyAdminAuthorization(address treasuryAccount,uint8 action,bytes32 paramsHash,uint256 policyEpoch,bytes32 nonce,uint64 deadline)"
    );
    /// @notice Bound on active signers and on entries in a signer synchronization batch.
    uint32 public constant MAX_SIGNERS = 255;
    uint256 private constant ERC1271_GAS = 500_000;
    bytes4 private constant ERC1271_MAGIC = 0x1626ba7e;

    mapping(address treasuryAccount => TransferPolicy) public policies;
    mapping(address treasuryAccount => mapping(address signer => uint32 weight)) public signerWeights;
    mapping(address treasuryAccount => mapping(bytes32 routeCommitment => bool)) public allowedRouteCommitments;
    mapping(bytes32 intentHash => bool) public consumedIntents;
    mapping(address treasuryAccount => mapping(bytes32 nonce => bool)) public usedAdminNonces;

    /// @notice Configuration changed; amount thresholds are deliberately omitted.
    event PolicyConfigured(address indexed treasuryAccount, uint256 policyEpoch);
    /// @notice Explicit enable/pause or automatic last-signer disable.
    event TransfersEnabledSet(address indexed treasuryAccount, bool enabled, uint256 policyEpoch);
    /// @notice An opaque destination commitment was allowed or revoked.
    event RouteCommitmentUpdated(
        address indexed treasuryAccount, bytes32 indexed routeCommitment, bool allowed, uint256 policyEpoch
    );
    /// @notice A pseudonymous on-chain signer's weight changed.
    event SignerWeightUpdated(address indexed treasuryAccount, address indexed signer, uint32 weight, uint256 policyEpoch);
    /// @notice Emitted once for every successful admin mutation, including no-op mutations.
    event PolicyEpochBumped(address indexed treasuryAccount, uint256 policyEpoch);
    /// @notice Records authorization only, without amounts, currencies, processor identifiers, or settlement claims.
    event TransferAuthorized(
        address indexed treasuryAccount,
        bytes32 indexed intentHash,
        bytes32 indexed routeCommitment,
        bytes32 payloadCommitment,
        uint256 policyEpoch,
        uint32 collectedWeight,
        uint8 distinctSigners,
        bool soloExceptionUsed,
        uint64 authorizedAt
    );

    error NotAuthorized();
    error PolicyDisabled();
    error RouteNotAllowed();
    error InvalidPolicyConfig();
    error InvalidEpoch();
    error IntentExpired();
    error IntentTtlExceeded();
    error IntentAlreadyConsumed();
    error InvalidAdminNonce();
    error DuplicateOrUnsortedSigners();
    error UnknownSigner();
    error InvalidSignature();
    error QuorumNotMet();
    error ZeroAddress();
    error ZeroCommitment();
    error WeightOverflow();
    error TooManySigners();

    /// @notice Creates the chain- and registry-bound EIP-712 domain, without privileged accounts.
    constructor() EIP712("TreasuryTransferPolicyRegistry", "1") {}

    /// @notice Configures the caller's policy; enabling requires at least one registered signer.
    function configurePolicy(PolicyConfigInput calldata config) external nonReentrant {
        _directAdmin(AdminAction.ConfigurePolicy, abi.encode(config));
    }

    /// @notice Sets the caller's transfer toggle without changing quorum configuration.
    function setEnabled(bool enabled) external nonReentrant {
        _directAdmin(AdminAction.SetEnabled, abi.encode(enabled));
    }

    /// @notice Allows or revokes an opaque destination commitment for the caller.
    function setRouteCommitment(bytes32 routeCommitment, bool allowed) external nonReentrant {
        _directAdmin(AdminAction.SetRouteCommitment, abi.encode(routeCommitment, allowed));
    }

    /// @notice Applies strictly address-sorted signer updates to the caller's policy.
    function syncSignerWeights(SignerWeightUpdate[] calldata updates) external nonReentrant {
        _directAdmin(AdminAction.SyncSignerWeights, abi.encode(updates));
    }

    /// @notice Disables the caller's transfers and invalidates outstanding signatures.
    function pauseTransfers() external nonReentrant {
        _directAdmin(AdminAction.PauseTransfers, abi.encode());
    }

    /// @notice Invalidates outstanding signatures without otherwise changing the caller's policy.
    function bumpPolicyEpoch() external nonReentrant {
        _directAdmin(AdminAction.BumpPolicyEpoch, abi.encode());
    }

    /// @notice Relays configuration signed by the treasury at the explicitly supplied current epoch.
    /// @dev paramsHash = keccak256(abi.encode(config)). All relays require the epoch before mutation.
    function configurePolicyWithSig(
        address treasuryAccount,
        PolicyConfigInput calldata config,
        uint256 policyEpoch,
        bytes32 nonce,
        uint64 deadline,
        bytes calldata treasurySignature
    ) external nonReentrant {
        PolicyAdminAuthorization memory authorization =
            _authorization(treasuryAccount, AdminAction.ConfigurePolicy, policyEpoch, nonce, deadline);
        _executeAdmin(authorization, abi.encode(config), treasurySignature, true);
    }

    /// @notice Relays a treasury-signed toggle; paramsHash = keccak256(abi.encode(enabled)).
    function setEnabledWithSig(
        address treasuryAccount,
        bool enabled,
        uint256 policyEpoch,
        bytes32 nonce,
        uint64 deadline,
        bytes calldata treasurySignature
    ) external nonReentrant {
        PolicyAdminAuthorization memory authorization =
            _authorization(treasuryAccount, AdminAction.SetEnabled, policyEpoch, nonce, deadline);
        _executeAdmin(authorization, abi.encode(enabled), treasurySignature, true);
    }

    /// @notice Relays a route change; paramsHash = keccak256(abi.encode(routeCommitment, allowed)).
    function setRouteCommitmentWithSig(
        address treasuryAccount,
        bytes32 routeCommitment,
        bool allowed,
        uint256 policyEpoch,
        bytes32 nonce,
        uint64 deadline,
        bytes calldata treasurySignature
    ) external nonReentrant {
        PolicyAdminAuthorization memory authorization =
            _authorization(treasuryAccount, AdminAction.SetRouteCommitment, policyEpoch, nonce, deadline);
        _executeAdmin(authorization, abi.encode(routeCommitment, allowed), treasurySignature, true);
    }

    /// @notice Relays sorted signer updates; paramsHash = keccak256(abi.encode(updates)).
    function syncSignerWeightsWithSig(
        address treasuryAccount,
        SignerWeightUpdate[] calldata updates,
        uint256 policyEpoch,
        bytes32 nonce,
        uint64 deadline,
        bytes calldata treasurySignature
    ) external nonReentrant {
        PolicyAdminAuthorization memory authorization =
            _authorization(treasuryAccount, AdminAction.SyncSignerWeights, policyEpoch, nonce, deadline);
        _executeAdmin(authorization, abi.encode(updates), treasurySignature, true);
    }

    /// @notice Relays a treasury-signed pause; paramsHash = keccak256(abi.encode()).
    function pauseTransfersWithSig(
        address treasuryAccount,
        uint256 policyEpoch,
        bytes32 nonce,
        uint64 deadline,
        bytes calldata treasurySignature
    ) external nonReentrant {
        PolicyAdminAuthorization memory authorization =
            _authorization(treasuryAccount, AdminAction.PauseTransfers, policyEpoch, nonce, deadline);
        _executeAdmin(authorization, abi.encode(), treasurySignature, true);
    }

    /// @notice Relays explicit revocation; paramsHash = keccak256(abi.encode()).
    function bumpPolicyEpochWithSig(
        address treasuryAccount,
        uint256 policyEpoch,
        bytes32 nonce,
        uint64 deadline,
        bytes calldata treasurySignature
    ) external nonReentrant {
        PolicyAdminAuthorization memory authorization =
            _authorization(treasuryAccount, AdminAction.BumpPolicyEpoch, policyEpoch, nonce, deadline);
        _executeAdmin(authorization, abi.encode(), treasurySignature, true);
    }

    /// @notice Returns the exact chain- and registry-bound treasury authorization digest.
    function policyAdminAuthorizationDigest(PolicyAdminAuthorization memory authorization)
        public
        view
        returns (bytes32)
    {
        return _hashTypedDataV4(keccak256(abi.encode(POLICY_ADMIN_AUTHORIZATION_TYPEHASH, authorization)));
    }

    /// @notice Returns the EIP-712 transfer digest, also used as intentHash throughout this registry.
    function transferIntentDigest(TransferIntent calldata intent) public view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(TRANSFER_INTENT_TYPEHASH, intent)));
    }

    /// @notice Checks commitments, policy, epoch, route, validity window, replay, signatures and weighted quorum.
    /// @dev Read-only verification neither reserves nor consumes an intent. Contract signatures are checked now.
    /// @return intentHash EIP-712 transfer digest.
    /// @return collectedWeight Sum of all supplied registered signer weights.
    /// @return distinctSigners Number of strictly sorted, individually verified signers.
    /// @return soloExceptionUsed Whether dual approval was replaced with the configured single-signer policy.
    function verifyTransferAuthorization(TransferIntent calldata intent, SignerApproval[] calldata approvals)
        public
        view
        returns (bytes32 intentHash, uint32 collectedWeight, uint8 distinctSigners, bool soloExceptionUsed)
    {
        if (intent.treasuryAccount == address(0)) revert ZeroAddress();
        if (intent.routeCommitment == bytes32(0) || intent.payloadCommitment == bytes32(0)) revert ZeroCommitment();
        TransferPolicy storage policy = policies[intent.treasuryAccount];
        if (!policy.enabled) revert PolicyDisabled();
        if (intent.policyEpoch != policy.policyEpoch) revert InvalidEpoch();
        if (!allowedRouteCommitments[intent.treasuryAccount][intent.routeCommitment]) revert RouteNotAllowed();
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp > intent.deadline) revert IntentExpired();
        // Subtraction after the expiry check avoids overflow in timestamp + TTL.
        // forge-lint: disable-next-line(block-timestamp)
        if (uint256(intent.deadline) - block.timestamp > policy.maxIntentTtlSeconds) revert IntentTtlExceeded();
        intentHash = transferIntentDigest(intent);
        if (consumedIntents[intentHash]) revert IntentAlreadyConsumed();

        bool needsDual = intent.amountUsdCents >= policy.dualApprovalThresholdUsdCents
            || (intent.isNonUsd && policy.nonUsdRequiresDualApproval);
        soloExceptionUsed = needsDual && policy.allowSoloSingleSigner && policy.activeSignerCount == 1;
        (collectedWeight, distinctSigners) = _verifyApprovals(intent.treasuryAccount, intentHash, approvals);
        uint8 requiredSigners = needsDual && !soloExceptionUsed ? policy.dualMinSigners : policy.singleMinSigners;
        uint32 requiredWeight = needsDual && !soloExceptionUsed ? policy.dualMinWeight : policy.singleMinWeight;
        if (distinctSigners < requiredSigners || collectedWeight < requiredWeight) revert QuorumNotMet();
    }

    /// @notice Verifies and permanently records an intent's authorization; does not execute a transfer.
    /// @dev Anyone may submit valid approvals. State is consumed before the zero-amount event is emitted.
    function consumeTransferAuthorization(TransferIntent calldata intent, SignerApproval[] calldata approvals)
        external
        nonReentrant
        returns (bytes32 intentHash, uint32 collectedWeight, uint8 distinctSigners, bool soloExceptionUsed)
    {
        (intentHash, collectedWeight, distinctSigners, soloExceptionUsed) = verifyTransferAuthorization(intent, approvals);
        consumedIntents[intentHash] = true;
        emit TransferAuthorized(
            intent.treasuryAccount,
            intentHash,
            intent.routeCommitment,
            intent.payloadCommitment,
            intent.policyEpoch,
            collectedWeight,
            distinctSigners,
            soloExceptionUsed,
            uint64(block.timestamp)
        );
    }

    /// @dev The direct path always administers msg.sender's policy, never another treasury's policy.
    function _directAdmin(AdminAction action, bytes memory params) private {
        PolicyAdminAuthorization memory authorization =
            _authorization(msg.sender, action, policies[msg.sender].policyEpoch, bytes32(0), 0);
        _executeAdmin(authorization, params, bytes(""), false);
    }

    /// @dev Builds the envelope; _executeAdmin derives paramsHash exclusively from the executed ABI parameters.
    function _authorization(
        address treasuryAccount,
        AdminAction action,
        uint256 policyEpoch,
        bytes32 nonce,
        uint64 deadline
    ) private pure returns (PolicyAdminAuthorization memory authorization) {
        authorization.treasuryAccount = treasuryAccount;
        authorization.action = action;
        authorization.policyEpoch = policyEpoch;
        authorization.nonce = nonce;
        authorization.deadline = deadline;
    }

    /// @dev Single authorization and mutation dispatch path shared by all twelve entry points.
    function _executeAdmin(
        PolicyAdminAuthorization memory authorization,
        bytes memory params,
        bytes memory treasurySignature,
        bool relayed
    ) private {
        authorization.paramsHash = keccak256(params);
        _authorizeAdmin(authorization, treasurySignature, relayed);
        address treasury = authorization.treasuryAccount;
        TransferPolicy storage policy = policies[treasury];
        ++policy.policyEpoch;
        AdminAction action = authorization.action;
        if (action == AdminAction.ConfigurePolicy) {
            _configurePolicy(treasury, abi.decode(params, (PolicyConfigInput)));
        } else if (action == AdminAction.SetEnabled) {
            _setEnabled(treasury, abi.decode(params, (bool)));
        } else if (action == AdminAction.SetRouteCommitment) {
            (bytes32 routeCommitment, bool allowed) = abi.decode(params, (bytes32, bool));
            if (routeCommitment == bytes32(0)) revert ZeroCommitment();
            allowedRouteCommitments[treasury][routeCommitment] = allowed;
            emit RouteCommitmentUpdated(treasury, routeCommitment, allowed, policy.policyEpoch);
        } else if (action == AdminAction.SyncSignerWeights) {
            _syncSignerWeights(treasury, abi.decode(params, (SignerWeightUpdate[])));
        } else if (action == AdminAction.PauseTransfers) {
            _setEnabled(treasury, false);
        }
        // BumpPolicyEpoch needs no further effect. All mutations emit this event exactly once.
        emit PolicyEpochBumped(treasury, policy.policyEpoch);
    }

    /// @dev Direct calls do not burn nonces. Relayed nonce changes roll back if verification or mutation fails.
    function _authorizeAdmin(
        PolicyAdminAuthorization memory authorization,
        bytes memory treasurySignature,
        bool relayed
    ) private {
        address treasury = authorization.treasuryAccount;
        if (treasury == address(0)) revert ZeroAddress();
        if (authorization.policyEpoch != policies[treasury].policyEpoch) revert InvalidEpoch();
        if (!relayed) {
            if (msg.sender != treasury) revert NotAuthorized();
            return;
        }
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp > authorization.deadline) revert IntentExpired();
        if (usedAdminNonces[treasury][authorization.nonce]) revert InvalidAdminNonce();
        usedAdminNonces[treasury][authorization.nonce] = true;
        if (!_isValidSignature(treasury, policyAdminAuthorizationDigest(authorization), treasurySignature)) {
            revert InvalidSignature();
        }
    }

    /// @dev Quorums may intentionally be unattainable; no operation silently weakens configured thresholds.
    function _configurePolicy(address treasury, PolicyConfigInput memory config) private {
        if (
            config.singleMinSigners < 1 || config.dualMinSigners < 2 || config.singleMinWeight == 0
                || config.dualMinWeight < config.singleMinWeight || config.maxIntentTtlSeconds < 60
                || config.maxIntentTtlSeconds > 86400
        ) revert InvalidPolicyConfig();
        TransferPolicy storage policy = policies[treasury];
        if (config.enabled && policy.activeSignerCount == 0) revert InvalidPolicyConfig();
        policy.enabled = config.enabled;
        policy.allowSoloSingleSigner = config.allowSoloSingleSigner;
        policy.nonUsdRequiresDualApproval = config.nonUsdRequiresDualApproval;
        policy.singleMinSigners = config.singleMinSigners;
        policy.dualMinSigners = config.dualMinSigners;
        policy.singleMinWeight = config.singleMinWeight;
        policy.dualMinWeight = config.dualMinWeight;
        policy.maxIntentTtlSeconds = config.maxIntentTtlSeconds;
        policy.dualApprovalThresholdUsdCents = config.dualApprovalThresholdUsdCents;
        emit PolicyConfigured(treasury, policy.policyEpoch);
        emit TransfersEnabledSet(treasury, config.enabled, policy.policyEpoch);
    }

    /// @dev Only validated configuration can set singleMinWeight; it is an initialization marker.
    function _setEnabled(address treasury, bool enabled) private {
        TransferPolicy storage policy = policies[treasury];
        if (enabled && (policy.activeSignerCount == 0 || policy.singleMinWeight == 0)) revert InvalidPolicyConfig();
        policy.enabled = enabled;
        emit TransfersEnabledSet(treasury, enabled, policy.policyEpoch);
    }

    /// @dev Count in uint256 and enforce the cap on the final batch result, allowing atomic replacements.
    /// Removing the last signer automatically disables transfers; adding signers never automatically re-enables.
    function _syncSignerWeights(address treasury, SignerWeightUpdate[] memory updates) private {
        if (updates.length > MAX_SIGNERS) revert TooManySigners();
        TransferPolicy storage policy = policies[treasury];
        uint256 activeCount = policy.activeSignerCount;
        address previous;
        for (uint256 i; i < updates.length; ++i) {
            SignerWeightUpdate memory update = updates[i];
            if (update.signer == address(0)) revert ZeroAddress();
            if (update.signer == treasury) revert InvalidPolicyConfig();
            if (update.signer <= previous) revert DuplicateOrUnsortedSigners();
            previous = update.signer;
            uint32 oldWeight = signerWeights[treasury][update.signer];
            if (oldWeight == 0 && update.weight > 0) ++activeCount;
            else if (oldWeight > 0 && update.weight == 0) --activeCount;
            signerWeights[treasury][update.signer] = update.weight;
            emit SignerWeightUpdated(treasury, update.signer, update.weight, policy.policyEpoch);
        }
        if (activeCount > type(uint32).max || activeCount > MAX_SIGNERS) revert TooManySigners();
        // forge-lint: disable-next-line(unsafe-typecast)
        policy.activeSignerCount = uint32(activeCount);
        if (activeCount == 0 && policy.enabled) _setEnabled(treasury, false);
    }

    /// @dev Verify every supplied approval, not merely a sufficient prefix. Never truncate overflowing weights.
    function _verifyApprovals(address treasury, bytes32 intentHash, SignerApproval[] calldata approvals)
        private
        view
        returns (uint32 collectedWeight, uint8 distinctSigners)
    {
        if (approvals.length == 0) revert QuorumNotMet();
        if (approvals.length > type(uint8).max) revert TooManySigners();
        address previous;
        uint256 weightSum;
        for (uint256 i; i < approvals.length; ++i) {
            address signer = approvals[i].signer;
            if (signer <= previous) revert DuplicateOrUnsortedSigners();
            previous = signer;
            uint32 weight = signerWeights[treasury][signer];
            if (weight == 0) revert UnknownSigner();
            if (!_isValidSignature(signer, intentHash, approvals[i].signature)) revert InvalidSignature();
            weightSum += weight;
            if (weightSum > type(uint32).max) revert WeightOverflow();
        }
        // forge-lint: disable-next-line(unsafe-typecast)
        collectedWeight = uint32(weightSum);
        distinctSigners = uint8(approvals.length);
    }

    /// @dev Strict ECDSA for EOAs; exact, canonically padded 32-byte ERC-1271 result for contract signers.
    /// The output buffer is capped at one word, including on failure; oversized returndata is never copied.
    function _isValidSignature(address signer, bytes32 digest, bytes memory signature) private view returns (bool valid) {
        if (signer.code.length == 0) {
            (address recovered, ECDSA.RecoverError error, bytes32 errorArg) = ECDSA.tryRecover(digest, signature);
            return error == ECDSA.RecoverError.NoError && errorArg == bytes32(0) && recovered == signer;
        }
        bytes memory callData = abi.encodeWithSelector(ERC1271_MAGIC, digest, signature);
        uint256 gasCap = ERC1271_GAS;
        assembly ("memory-safe") {
            mstore(0x00, 0)
            let success := staticcall(gasCap, signer, add(callData, 0x20), mload(callData), 0x00, 0x20)
            valid := and(and(success, eq(returndatasize(), 0x20)), eq(mload(0x00), shl(224, 0x1626ba7e)))
        }
    }
}

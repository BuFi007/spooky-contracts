// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title TreasuryTransferAgentPolicyRegistry
/// @notice Non-custodial, ownerless registry in which a treasury account scopes what one workspace agent key may
/// authorize, using a treasury-signed grant and single-use agent-signed intents with period and lifetime spend caps.
/// @dev Holds no ETH or tokens, has no owner, admin, proxy or upgrade path, and makes no external calls except
/// bounded (500_000 gas) ERC-1271 staticcalls. Its EIP-712 domain ("TreasuryTransferAgentPolicyRegistry", "1") and
/// type strings differ from TreasuryTransferPolicyRegistry, so signatures cannot cross-replay between the two.
/// Commitments must be salted off-chain. Amounts are verified and accumulated but never emitted. Calldata is public.
/// Grants and intents are bearer authorizations: consumption is permissionless and is not proof of settlement.
/// Every admin mutation bumps the policy epoch, which invalidates all outstanding grants; re-sign after any change.
contract TreasuryTransferAgentPolicyRegistry is EIP712, ReentrancyGuard {
    /// @notice Finite, non-interchangeable agent action types (encoded as uint8 in EIP-712).
    /// None is always rejected. InboundProcessorSweep: opt-in standard/0-fee inbound processor sweeps to the
    /// treasury's own Bridge Virtual Account landing strictly in the Treasury MSCA. OffchainApiPayment: off-chain
    /// automated API payments such as x402, scoped cards and approved API providers.
    enum AgentActionType {
        None,
        InboundProcessorSweep,
        OffchainApiPayment
    }

    /// @notice Finite, separately signed treasury administration operations (encoded as uint8 in EIP-712).
    enum AdminAction {
        ConfigurePolicy,
        SetEnabled,
        SetAgentKey,
        SetRouteCommitment,
        RevokeGrant,
        PauseAgent,
        BumpPolicyEpoch
    }

    /// @notice Per-treasury agent policy; policyEpoch is contract-maintained and starts at 1 on first admin action.
    struct AgentPolicy {
        bool enabled;
        address agentKey;
        uint256 erc8004IdentityId;
        uint64 maxIntentTtlSeconds;
        uint256 policyEpoch;
    }

    /// @notice Caller-configurable policy fields, excluding the epoch.
    struct AgentPolicyConfigInput {
        bool enabled;
        address agentKey;
        uint256 erc8004IdentityId;
        uint64 maxIntentTtlSeconds;
    }

    /// @notice Treasury signature envelope for relayed administration; action is encoded as uint8 in EIP-712.
    struct AgentPolicyAdminAuthorization {
        address treasuryAccount;
        AdminAction action;
        bytes32 paramsHash;
        uint256 policyEpoch;
        bytes32 nonce;
        uint64 deadline;
    }

    /// @notice Triple-bound (treasury, agent key, ERC-8004 identity) grant signed by the treasury account.
    struct AgentPolicyGrant {
        address treasuryAccount;
        address agentKey;
        uint256 erc8004IdentityId;
        uint8 actionType;
        bytes32 routeCommitment;
        uint256 maxPerIntentUsdCents;
        uint256 periodLimitUsdCents;
        uint64 refreshIntervalSeconds;
        uint256 totalLimitUsdCents;
        uint64 validAfter;
        uint64 validUntil;
        uint256 policyEpoch;
        bytes32 grantNonce;
    }

    /// @notice Single-use execution intent co-signed by the agent key against one exact grant.
    struct AgentExecutionIntent {
        address treasuryAccount;
        bytes32 grantHash;
        bytes32 payloadCommitment;
        uint256 amountUsdCents;
        bytes32 intentNonce;
        uint64 deadline;
    }

    /// @notice EIP-712 grant type.
    bytes32 public constant AGENT_POLICY_GRANT_TYPEHASH = keccak256(
        "AgentPolicyGrant(address treasuryAccount,address agentKey,uint256 erc8004IdentityId,uint8 actionType,bytes32 routeCommitment,uint256 maxPerIntentUsdCents,uint256 periodLimitUsdCents,uint64 refreshIntervalSeconds,uint256 totalLimitUsdCents,uint64 validAfter,uint64 validUntil,uint256 policyEpoch,bytes32 grantNonce)"
    );
    /// @notice EIP-712 execution intent type; its digest is also the replay-protection key.
    bytes32 public constant AGENT_EXECUTION_INTENT_TYPEHASH = keccak256(
        "AgentExecutionIntent(address treasuryAccount,bytes32 grantHash,bytes32 payloadCommitment,uint256 amountUsdCents,bytes32 intentNonce,uint64 deadline)"
    );
    /// @notice EIP-712 treasury administration type.
    bytes32 public constant AGENT_POLICY_ADMIN_AUTHORIZATION_TYPEHASH = keccak256(
        "AgentPolicyAdminAuthorization(address treasuryAccount,uint8 action,bytes32 paramsHash,uint256 policyEpoch,bytes32 nonce,uint64 deadline)"
    );
    uint256 private constant ERC1271_GAS = 500_000;
    bytes4 private constant ERC1271_MAGIC = 0x1626ba7e;

    mapping(address treasuryAccount => AgentPolicy) public policies;
    mapping(address treasuryAccount => mapping(uint8 actionType => mapping(bytes32 routeCommitment => bool))) public
        allowedRouteCommitments;
    mapping(address treasuryAccount => mapping(bytes32 grantHash => bool)) public revokedGrants;
    mapping(bytes32 intentHash => bool) public consumedIntents;
    mapping(address treasuryAccount => mapping(bytes32 nonce => bool)) public usedAdminNonces;
    mapping(bytes32 grantHash => mapping(uint256 periodIndex => uint256)) public periodSpent;
    mapping(bytes32 grantHash => uint256) public totalSpent;

    /// @notice Policy configured; limits are deliberately omitted.
    event AgentPolicyConfigured(
        address indexed treasuryAccount,
        address indexed agentKey,
        uint256 erc8004IdentityId,
        uint64 maxIntentTtlSeconds,
        bool enabled,
        uint256 policyEpoch
    );
    /// @notice Agent enabled, or paused.
    event AgentEnabledSet(address indexed treasuryAccount, bool enabled, uint256 policyEpoch);
    /// @notice Agent key replaced.
    event AgentKeySet(address indexed treasuryAccount, address indexed agentKey, uint256 policyEpoch);
    /// @notice An opaque route commitment was allowed or disallowed for exactly one action type.
    event RouteCommitmentUpdated(
        address indexed treasuryAccount,
        uint8 indexed actionType,
        bytes32 indexed routeCommitment,
        bool allowed,
        uint256 policyEpoch
    );
    /// @notice A grant was permanently revoked.
    event GrantRevoked(address indexed treasuryAccount, bytes32 indexed grantHash, uint256 policyEpoch);
    /// @notice Emitted exactly once for every successful admin mutation, including no-op mutations.
    event PolicyEpochBumped(address indexed treasuryAccount, uint256 policyEpoch);
    /// @notice Records authorization only, without amounts, processors, vendors or settlement claims.
    event AgentActionAuthorized(
        address indexed treasuryAccount,
        address indexed agentKey,
        bytes32 indexed intentHash,
        bytes32 grantHash,
        uint8 actionType,
        bytes32 routeCommitment,
        bytes32 payloadCommitment,
        uint256 policyEpoch,
        uint256 periodIndex,
        uint64 authorizedAt
    );

    error NotAuthorized();
    error ZeroAddress();
    error ZeroCommitment();
    error InvalidPolicyConfig();
    error InvalidActionType();
    error InvalidEpoch(uint256 expected, uint256 supplied);
    error InvalidAdminNonce();
    error AdminAuthorizationExpired();
    error InvalidSignature(address signer, bytes32 digest);
    error InvalidGrant();
    error PolicyDisabled();
    error AgentKeyMismatch(address expected, address supplied);
    error IdentityMismatch(uint256 expected, uint256 supplied);
    error RouteNotAllowed(uint8 actionType, bytes32 routeCommitment);
    error GrantNotYetValid();
    error GrantExpired();
    error GrantIsRevoked();
    error TreasuryMismatch();
    error GrantHashMismatch();
    error InvalidAmount();
    error IntentExpired(uint64 deadline);
    error IntentTtlExceeded(uint64 maxIntentTtlSeconds);
    error IntentAlreadyConsumed();
    error PeriodLimitExceeded(uint256 periodIndex, uint256 remaining);
    error TotalLimitExceeded(uint256 remaining);
    error InvalidTreasurySignature(address signer, bytes32 digest);
    error InvalidAgentSignature(address signer, bytes32 digest);

    /// @notice Creates the chain- and registry-bound EIP-712 domain, without privileged accounts.
    constructor() EIP712("TreasuryTransferAgentPolicyRegistry", "1") {}

    // ------------------------------------------------------------------------------------------------------------
    // Direct administration: always administers msg.sender, never another treasury.
    // ------------------------------------------------------------------------------------------------------------

    /// @notice Sets enabled, agent key, ERC-8004 identity (0 for none) and intent TTL for the caller.
    function configurePolicy(AgentPolicyConfigInput calldata config) external nonReentrant {
        _directAdmin(AdminAction.ConfigurePolicy, abi.encode(config));
    }

    /// @notice Enables or disables the caller's agent.
    function setEnabled(bool enabled) external nonReentrant {
        _directAdmin(AdminAction.SetEnabled, abi.encode(enabled));
    }

    /// @notice Replaces the caller's agent key.
    function setAgentKey(address agentKey) external nonReentrant {
        _directAdmin(AdminAction.SetAgentKey, abi.encode(agentKey));
    }

    /// @notice Allows or disallows a route commitment for one action type (1 or 2) of the caller.
    function setRouteCommitment(uint8 actionType, bytes32 routeCommitment, bool allowed) external nonReentrant {
        _directAdmin(AdminAction.SetRouteCommitment, abi.encode(actionType, routeCommitment, allowed));
    }

    /// @notice Permanently revokes a grant of the caller by its EIP-712 digest.
    function revokeGrant(bytes32 grantHash) external nonReentrant {
        _directAdmin(AdminAction.RevokeGrant, abi.encode(grantHash));
    }

    /// @notice Disables the caller's agent and invalidates outstanding grants.
    function pauseAgent() external nonReentrant {
        _directAdmin(AdminAction.PauseAgent, abi.encode());
    }

    /// @notice Invalidates the caller's outstanding grants without other changes.
    function bumpPolicyEpoch() external nonReentrant {
        _directAdmin(AdminAction.BumpPolicyEpoch, abi.encode());
    }

    // ------------------------------------------------------------------------------------------------------------
    // Relayed administration: permissionless submission of a treasury-signed authorization.
    // paramsHash = keccak256(abi.encode(<parameters in declared order>)); all require the explicit current epoch.
    // ------------------------------------------------------------------------------------------------------------

    /// @notice Relays configurePolicy; paramsHash = keccak256(abi.encode(config)).
    function configurePolicyWithSig(
        address treasuryAccount,
        AgentPolicyConfigInput calldata config,
        uint256 policyEpoch,
        bytes32 nonce,
        uint64 deadline,
        bytes calldata treasurySignature
    ) external nonReentrant {
        _relayAdmin(
            treasuryAccount, AdminAction.ConfigurePolicy, abi.encode(config), policyEpoch, nonce, deadline, treasurySignature
        );
    }

    /// @notice Relays setEnabled; paramsHash = keccak256(abi.encode(enabled)).
    function setEnabledWithSig(
        address treasuryAccount,
        bool enabled,
        uint256 policyEpoch,
        bytes32 nonce,
        uint64 deadline,
        bytes calldata treasurySignature
    ) external nonReentrant {
        _relayAdmin(
            treasuryAccount, AdminAction.SetEnabled, abi.encode(enabled), policyEpoch, nonce, deadline, treasurySignature
        );
    }

    /// @notice Relays setAgentKey; paramsHash = keccak256(abi.encode(agentKey)).
    function setAgentKeyWithSig(
        address treasuryAccount,
        address agentKey,
        uint256 policyEpoch,
        bytes32 nonce,
        uint64 deadline,
        bytes calldata treasurySignature
    ) external nonReentrant {
        _relayAdmin(
            treasuryAccount, AdminAction.SetAgentKey, abi.encode(agentKey), policyEpoch, nonce, deadline, treasurySignature
        );
    }

    /// @notice Relays setRouteCommitment; paramsHash = keccak256(abi.encode(uint8 actionType, routeCommitment, allowed)).
    function setRouteCommitmentWithSig(
        address treasuryAccount,
        uint8 actionType,
        bytes32 routeCommitment,
        bool allowed,
        uint256 policyEpoch,
        bytes32 nonce,
        uint64 deadline,
        bytes calldata treasurySignature
    ) external nonReentrant {
        _relayAdmin(
            treasuryAccount,
            AdminAction.SetRouteCommitment,
            abi.encode(actionType, routeCommitment, allowed),
            policyEpoch,
            nonce,
            deadline,
            treasurySignature
        );
    }

    /// @notice Relays revokeGrant; paramsHash = keccak256(abi.encode(grantHash)).
    function revokeGrantWithSig(
        address treasuryAccount,
        bytes32 grantHash,
        uint256 policyEpoch,
        bytes32 nonce,
        uint64 deadline,
        bytes calldata treasurySignature
    ) external nonReentrant {
        _relayAdmin(
            treasuryAccount, AdminAction.RevokeGrant, abi.encode(grantHash), policyEpoch, nonce, deadline, treasurySignature
        );
    }

    /// @notice Relays pauseAgent; paramsHash = keccak256(abi.encode()).
    function pauseAgentWithSig(
        address treasuryAccount,
        uint256 policyEpoch,
        bytes32 nonce,
        uint64 deadline,
        bytes calldata treasurySignature
    ) external nonReentrant {
        _relayAdmin(treasuryAccount, AdminAction.PauseAgent, abi.encode(), policyEpoch, nonce, deadline, treasurySignature);
    }

    /// @notice Relays bumpPolicyEpoch; paramsHash = keccak256(abi.encode()).
    function bumpPolicyEpochWithSig(
        address treasuryAccount,
        uint256 policyEpoch,
        bytes32 nonce,
        uint64 deadline,
        bytes calldata treasurySignature
    ) external nonReentrant {
        _relayAdmin(
            treasuryAccount, AdminAction.BumpPolicyEpoch, abi.encode(), policyEpoch, nonce, deadline, treasurySignature
        );
    }

    /// @notice Returns the exact chain- and registry-bound treasury administration digest.
    function agentPolicyAdminDigest(AgentPolicyAdminAuthorization calldata auth) external view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(AGENT_POLICY_ADMIN_AUTHORIZATION_TYPEHASH, auth)));
    }

    /// @notice Returns the EIP-712 grant digest, which is the grantHash used throughout this registry.
    function agentPolicyGrantDigest(AgentPolicyGrant calldata grant) external view returns (bytes32) {
        return _grantDigest(grant);
    }

    /// @notice Returns the EIP-712 intent digest, which is the intentHash used throughout this registry.
    function agentExecutionIntentDigest(AgentExecutionIntent calldata intent) external view returns (bytes32) {
        return _intentDigest(intent);
    }

    /// @notice Spend period of a grant at a timestamp, anchored at validAfter.
    function currentPeriodIndex(AgentPolicyGrant calldata grant, uint64 atTimestamp) public pure returns (uint256) {
        if (grant.refreshIntervalSeconds == 0 || atTimestamp < grant.validAfter) revert InvalidGrant();
        return (uint256(atTimestamp) - grant.validAfter) / grant.refreshIntervalSeconds;
    }

    /// @notice Checks policy, grant, intent, replay, caps and both signatures without reserving anything.
    /// @dev The treasury signs the grant digest and the agent key signs the intent digest, each as an EOA
    /// (ECDSA) or an ERC-1271 smart account. Contract signatures are evaluated now and can change before consumption.
    /// @return grantHash EIP-712 grant digest.
    /// @return intentHash EIP-712 intent digest.
    /// @return periodIndex Spend period the intent falls into at the current block time.
    /// @return newPeriodSpent Period spend after this intent.
    /// @return newTotalSpent Lifetime spend after this intent.
    function verifyAgentExecution(
        AgentPolicyGrant calldata grant,
        bytes calldata treasurySignature,
        AgentExecutionIntent calldata intent,
        bytes calldata agentSignature
    )
        public
        view
        returns (bytes32 grantHash, bytes32 intentHash, uint256 periodIndex, uint256 newPeriodSpent, uint256 newTotalSpent)
    {
        _checkGrantShape(grant);
        _checkGrantPolicy(grant);
        grantHash = _grantDigest(grant);
        _checkIntent(grant, intent, grantHash);
        intentHash = _intentDigest(intent);
        if (consumedIntents[intentHash]) revert IntentAlreadyConsumed();
        periodIndex = currentPeriodIndex(grant, uint64(block.timestamp));
        (newPeriodSpent, newTotalSpent) = _checkLimits(grant, intent.amountUsdCents, grantHash, periodIndex);
        if (!_isValidSignature(grant.treasuryAccount, grantHash, treasurySignature)) {
            revert InvalidTreasurySignature(grant.treasuryAccount, grantHash);
        }
        if (!_isValidSignature(grant.agentKey, intentHash, agentSignature)) {
            revert InvalidAgentSignature(grant.agentKey, intentHash);
        }
    }

    /// @notice Verifies and permanently records an intent's authorization and spend; does not move any funds.
    /// @dev Permissionless. State is committed before the event, which omits amounts and counterparties.
    function consumeAgentExecution(
        AgentPolicyGrant calldata grant,
        bytes calldata treasurySignature,
        AgentExecutionIntent calldata intent,
        bytes calldata agentSignature
    ) external nonReentrant returns (bytes32 grantHash, bytes32 intentHash, uint256 periodIndex) {
        uint256 newPeriodSpent;
        uint256 newTotalSpent;
        (grantHash, intentHash, periodIndex, newPeriodSpent, newTotalSpent) =
            verifyAgentExecution(grant, treasurySignature, intent, agentSignature);
        consumedIntents[intentHash] = true;
        periodSpent[grantHash][periodIndex] = newPeriodSpent;
        totalSpent[grantHash] = newTotalSpent;
        _emitAuthorized(grant, intent.payloadCommitment, grantHash, intentHash, periodIndex);
    }

    // ------------------------------------------------------------------------------------------------------------
    // Verification helpers
    // ------------------------------------------------------------------------------------------------------------

    /// @dev Structural grant validity; also guarantees every limit is positive and ordered.
    function _checkGrantShape(AgentPolicyGrant calldata grant) private pure {
        if (grant.treasuryAccount == address(0)) revert ZeroAddress();
        if (grant.agentKey == address(0) || grant.agentKey == grant.treasuryAccount) revert InvalidGrant();
        if (!_isSupportedAction(grant.actionType)) revert InvalidActionType();
        if (grant.routeCommitment == bytes32(0) || grant.grantNonce == bytes32(0)) revert ZeroCommitment();
        // maxPerIntent > 0 and maxPerIntent <= periodLimit <= totalLimit also imply all three are positive.
        if (
            grant.maxPerIntentUsdCents == 0 || grant.maxPerIntentUsdCents > grant.periodLimitUsdCents
                || grant.periodLimitUsdCents > grant.totalLimitUsdCents
        ) revert InvalidGrant();
        if (grant.refreshIntervalSeconds < 60 || grant.refreshIntervalSeconds > 31_536_000) revert InvalidGrant();
        if (grant.validAfter == 0 || grant.validUntil <= grant.validAfter) revert InvalidGrant();
    }

    /// @dev Binding of the grant to the live policy, epoch, route allowlist and validity window.
    function _checkGrantPolicy(AgentPolicyGrant calldata grant) private view {
        AgentPolicy storage policy = policies[grant.treasuryAccount];
        if (!policy.enabled) revert PolicyDisabled();
        if (policy.agentKey != grant.agentKey) revert AgentKeyMismatch(policy.agentKey, grant.agentKey);
        if (policy.erc8004IdentityId != grant.erc8004IdentityId) {
            revert IdentityMismatch(policy.erc8004IdentityId, grant.erc8004IdentityId);
        }
        if (grant.policyEpoch != policy.policyEpoch) revert InvalidEpoch(policy.policyEpoch, grant.policyEpoch);
        if (!allowedRouteCommitments[grant.treasuryAccount][grant.actionType][grant.routeCommitment]) {
            revert RouteNotAllowed(grant.actionType, grant.routeCommitment);
        }
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < grant.validAfter) revert GrantNotYetValid();
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp > grant.validUntil) revert GrantExpired();
    }

    /// @dev Intent bound to the exact grant digest, within per-intent cap and TTL, and not revoked.
    function _checkIntent(AgentPolicyGrant calldata grant, AgentExecutionIntent calldata intent, bytes32 grantHash)
        private
        view
    {
        if (intent.treasuryAccount != grant.treasuryAccount) revert TreasuryMismatch();
        if (intent.grantHash != grantHash) revert GrantHashMismatch();
        if (revokedGrants[grant.treasuryAccount][grantHash]) revert GrantIsRevoked();
        if (intent.payloadCommitment == bytes32(0) || intent.intentNonce == bytes32(0)) revert ZeroCommitment();
        if (intent.amountUsdCents == 0 || intent.amountUsdCents > grant.maxPerIntentUsdCents) revert InvalidAmount();
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp > intent.deadline) revert IntentExpired(intent.deadline);
        // Subtraction after the expiry check avoids overflow in timestamp + TTL.
        uint64 maxTtl = policies[grant.treasuryAccount].maxIntentTtlSeconds;
        // forge-lint: disable-next-line(block-timestamp)
        if (uint256(intent.deadline) - block.timestamp > maxTtl) revert IntentTtlExceeded(maxTtl);
    }

    /// @dev Spent amounts never exceed their limits, so the subtractions cannot underflow and sums cannot overflow.
    function _checkLimits(AgentPolicyGrant calldata grant, uint256 amount, bytes32 grantHash, uint256 periodIndex)
        private
        view
        returns (uint256 newPeriodSpent, uint256 newTotalSpent)
    {
        uint256 periodSpentNow = periodSpent[grantHash][periodIndex];
        if (amount > grant.periodLimitUsdCents - periodSpentNow) {
            revert PeriodLimitExceeded(periodIndex, grant.periodLimitUsdCents - periodSpentNow);
        }
        uint256 totalSpentNow = totalSpent[grantHash];
        if (amount > grant.totalLimitUsdCents - totalSpentNow) {
            revert TotalLimitExceeded(grant.totalLimitUsdCents - totalSpentNow);
        }
        newPeriodSpent = periodSpentNow + amount;
        newTotalSpent = totalSpentNow + amount;
    }

    function _emitAuthorized(
        AgentPolicyGrant calldata grant,
        bytes32 payloadCommitment,
        bytes32 grantHash,
        bytes32 intentHash,
        uint256 periodIndex
    ) private {
        emit AgentActionAuthorized(
            grant.treasuryAccount,
            grant.agentKey,
            intentHash,
            grantHash,
            grant.actionType,
            grant.routeCommitment,
            payloadCommitment,
            grant.policyEpoch,
            periodIndex,
            uint64(block.timestamp)
        );
    }

    function _isSupportedAction(uint8 actionType) private pure returns (bool) {
        return actionType == uint8(AgentActionType.InboundProcessorSweep)
            || actionType == uint8(AgentActionType.OffchainApiPayment);
    }

    function _grantDigest(AgentPolicyGrant calldata grant) private view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(AGENT_POLICY_GRANT_TYPEHASH, grant)));
    }

    function _intentDigest(AgentExecutionIntent calldata intent) private view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(AGENT_EXECUTION_INTENT_TYPEHASH, intent)));
    }

    // ------------------------------------------------------------------------------------------------------------
    // Administration internals
    // ------------------------------------------------------------------------------------------------------------

    /// @dev The direct path always administers msg.sender's policy and burns no nonce.
    function _directAdmin(AdminAction action, bytes memory params) private {
        _executeAdmin(
            _authorization(msg.sender, action, policies[msg.sender].policyEpoch, bytes32(0), 0), params, bytes(""), false
        );
    }

    function _relayAdmin(
        address treasuryAccount,
        AdminAction action,
        bytes memory params,
        uint256 policyEpoch,
        bytes32 nonce,
        uint64 deadline,
        bytes calldata treasurySignature
    ) private {
        _executeAdmin(_authorization(treasuryAccount, action, policyEpoch, nonce, deadline), params, treasurySignature, true);
    }

    function _authorization(address treasuryAccount, AdminAction action, uint256 policyEpoch, bytes32 nonce, uint64 deadline)
        private
        pure
        returns (AgentPolicyAdminAuthorization memory authorization)
    {
        authorization.treasuryAccount = treasuryAccount;
        authorization.action = action;
        authorization.policyEpoch = policyEpoch;
        authorization.nonce = nonce;
        authorization.deadline = deadline;
    }

    /// @dev Single authorization and mutation path shared by every admin entry point. paramsHash is derived
    /// exclusively from the exact ABI parameters that are then executed.
    function _executeAdmin(
        AgentPolicyAdminAuthorization memory authorization,
        bytes memory params,
        bytes memory treasurySignature,
        bool relayed
    ) private {
        authorization.paramsHash = keccak256(params);
        _authorizeAdmin(authorization, treasurySignature, relayed);
        address treasury = authorization.treasuryAccount;
        AgentPolicy storage policy = policies[treasury];
        ++policy.policyEpoch;
        AdminAction action = authorization.action;
        if (action == AdminAction.ConfigurePolicy) {
            _configurePolicy(treasury, abi.decode(params, (AgentPolicyConfigInput)));
        } else if (action == AdminAction.SetEnabled) {
            _setEnabled(treasury, abi.decode(params, (bool)));
        } else if (action == AdminAction.SetAgentKey) {
            address agentKey = abi.decode(params, (address));
            if (agentKey == address(0) || agentKey == treasury) revert InvalidPolicyConfig();
            policy.agentKey = agentKey;
            emit AgentKeySet(treasury, agentKey, policy.policyEpoch);
        } else if (action == AdminAction.SetRouteCommitment) {
            (uint8 actionType, bytes32 routeCommitment, bool allowed) = abi.decode(params, (uint8, bytes32, bool));
            if (!_isSupportedAction(actionType)) revert InvalidActionType();
            if (routeCommitment == bytes32(0)) revert ZeroCommitment();
            allowedRouteCommitments[treasury][actionType][routeCommitment] = allowed;
            emit RouteCommitmentUpdated(treasury, actionType, routeCommitment, allowed, policy.policyEpoch);
        } else if (action == AdminAction.RevokeGrant) {
            bytes32 grantHash = abi.decode(params, (bytes32));
            if (grantHash == bytes32(0)) revert ZeroCommitment();
            revokedGrants[treasury][grantHash] = true;
            emit GrantRevoked(treasury, grantHash, policy.policyEpoch);
        } else if (action == AdminAction.PauseAgent) {
            _setEnabled(treasury, false);
        }
        // BumpPolicyEpoch needs no further effect. Every mutation emits this event exactly once.
        emit PolicyEpochBumped(treasury, policy.policyEpoch);
    }

    /// @dev Relayed nonce consumption rolls back if verification or mutation later fails.
    function _authorizeAdmin(AgentPolicyAdminAuthorization memory authorization, bytes memory treasurySignature, bool relayed)
        private
    {
        address treasury = authorization.treasuryAccount;
        if (treasury == address(0)) revert ZeroAddress();
        uint256 currentEpoch = policies[treasury].policyEpoch;
        if (authorization.policyEpoch != currentEpoch) revert InvalidEpoch(currentEpoch, authorization.policyEpoch);
        if (!relayed) {
            if (msg.sender != treasury) revert NotAuthorized();
            return;
        }
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp > authorization.deadline) revert AdminAuthorizationExpired();
        if (authorization.nonce == bytes32(0) || usedAdminNonces[treasury][authorization.nonce]) {
            revert InvalidAdminNonce();
        }
        usedAdminNonces[treasury][authorization.nonce] = true;
        bytes32 digest = _hashTypedDataV4(keccak256(abi.encode(AGENT_POLICY_ADMIN_AUTHORIZATION_TYPEHASH, authorization)));
        if (!_isValidSignature(treasury, digest, treasurySignature)) revert InvalidSignature(treasury, digest);
    }

    function _configurePolicy(address treasury, AgentPolicyConfigInput memory config) private {
        if (config.maxIntentTtlSeconds < 60 || config.maxIntentTtlSeconds > 86_400) revert InvalidPolicyConfig();
        if (config.agentKey == treasury || (config.enabled && config.agentKey == address(0))) {
            revert InvalidPolicyConfig();
        }
        AgentPolicy storage policy = policies[treasury];
        policy.enabled = config.enabled;
        policy.agentKey = config.agentKey;
        policy.erc8004IdentityId = config.erc8004IdentityId;
        policy.maxIntentTtlSeconds = config.maxIntentTtlSeconds;
        emit AgentPolicyConfigured(
            treasury, config.agentKey, config.erc8004IdentityId, config.maxIntentTtlSeconds, config.enabled, policy.policyEpoch
        );
    }

    /// @dev Enabling requires a configured agent key and TTL (maxIntentTtlSeconds is the initialization marker).
    function _setEnabled(address treasury, bool enabled) private {
        AgentPolicy storage policy = policies[treasury];
        if (enabled && (policy.agentKey == address(0) || policy.maxIntentTtlSeconds == 0)) revert InvalidPolicyConfig();
        policy.enabled = enabled;
        emit AgentEnabledSet(treasury, enabled, policy.policyEpoch);
    }

    /// @dev Strict ECDSA for code-less signers; exact, canonically padded 32-byte ERC-1271 result for contracts.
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

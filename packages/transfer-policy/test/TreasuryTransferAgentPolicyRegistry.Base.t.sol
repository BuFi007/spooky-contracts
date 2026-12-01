// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TreasuryTransferAgentPolicyRegistry as R} from "../src/bufi/transfer-policy/TreasuryTransferAgentPolicyRegistry.sol";
import {MockSCA} from "./helpers/AgentMocks.sol";

/// @dev Shared helpers (no tests). Inherited by the unit base and by the invariant handler.
abstract contract AgentRegHelpers is Test {
    R internal reg;

    uint256 internal constant T_PK = 0xA11CE; // EOA treasury
    uint256 internal constant A_PK = 0xB0B; // EOA agent
    uint256 internal constant TO_PK = 0xC0DE01; // owner key of SCA treasury
    uint256 internal constant AO_PK = 0xC0DE02; // owner key of SCA agent
    uint256 internal constant X_PK = 0xBAD; // unrelated key

    uint64 internal constant T0 = 1_700_000_000;
    uint64 internal constant TTL = 3600;
    bytes32 internal constant ROUTE1 = keccak256("route-1");
    bytes32 internal constant ROUTE2 = keccak256("route-2");
    bytes32 internal constant PAYLOAD = keccak256("payload");

    string internal constant GRANT_T =
        "AgentPolicyGrant(address treasuryAccount,address agentKey,uint256 erc8004IdentityId,uint8 actionType,bytes32 routeCommitment,uint256 maxPerIntentUsdCents,uint256 periodLimitUsdCents,uint64 refreshIntervalSeconds,uint256 totalLimitUsdCents,uint64 validAfter,uint64 validUntil,uint256 policyEpoch,bytes32 grantNonce)";
    string internal constant INTENT_T =
        "AgentExecutionIntent(address treasuryAccount,bytes32 grantHash,bytes32 payloadCommitment,uint256 amountUsdCents,bytes32 intentNonce,uint64 deadline)";
    string internal constant ADMIN_T =
        "AgentPolicyAdminAuthorization(address treasuryAccount,uint8 action,bytes32 paramsHash,uint256 policyEpoch,bytes32 nonce,uint64 deadline)";

    struct Env {
        address t;
        uint256 epoch;
        bytes32 nonce;
        uint64 deadline;
        bytes sig;
    }

    struct Bundle {
        R.AgentPolicyGrant g;
        bytes tSig;
        R.AgentExecutionIntent i;
        bytes aSig;
    }

    // ------------------------------------------------------------------ EIP-712 manual hashing
    function _domainSeparator(address registry) internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("TreasuryTransferAgentPolicyRegistry"),
                keccak256("1"),
                block.chainid,
                registry
            )
        );
    }

    function _typed(address registry, bytes32 structHash) internal view returns (bytes32) {
        return keccak256(abi.encodePacked("\x19\x01", _domainSeparator(registry), structHash));
    }

    function _mGrantStruct(R.AgentPolicyGrant memory g) internal pure returns (bytes32) {
        return keccak256(
            bytes.concat(
                abi.encode(
                    keccak256(bytes(GRANT_T)),
                    g.treasuryAccount,
                    g.agentKey,
                    g.erc8004IdentityId,
                    g.actionType,
                    g.routeCommitment,
                    g.maxPerIntentUsdCents
                ),
                abi.encode(
                    g.periodLimitUsdCents,
                    g.refreshIntervalSeconds,
                    g.totalLimitUsdCents,
                    g.validAfter,
                    g.validUntil,
                    g.policyEpoch,
                    g.grantNonce
                )
            )
        );
    }

    function _mGrant(address registry, R.AgentPolicyGrant memory g) internal view returns (bytes32) {
        return _typed(registry, _mGrantStruct(g));
    }

    function _mIntent(address registry, R.AgentExecutionIntent memory i) internal view returns (bytes32) {
        return _typed(
            registry,
            keccak256(
                abi.encode(
                    keccak256(bytes(INTENT_T)),
                    i.treasuryAccount,
                    i.grantHash,
                    i.payloadCommitment,
                    i.amountUsdCents,
                    i.intentNonce,
                    i.deadline
                )
            )
        );
    }

    function _mAdmin(
        address registry,
        address t,
        uint8 action,
        bytes32 paramsHash,
        uint256 epoch,
        bytes32 nonce,
        uint64 deadline
    ) internal view returns (bytes32) {
        return _typed(
            registry,
            keccak256(abi.encode(keccak256(bytes(ADMIN_T)), t, action, paramsHash, epoch, nonce, deadline))
        );
    }

    function _sign(uint256 pk, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    // ------------------------------------------------------------------ policy / grant builders
    function _cfg(bool enabled, address key, uint256 id, uint64 ttl)
        internal
        pure
        returns (R.AgentPolicyConfigInput memory)
    {
        return R.AgentPolicyConfigInput(enabled, key, id, ttl);
    }

    function _epochOf(address t) internal view returns (uint256 e) {
        (,,,, e) = reg.policies(t);
    }

    /// @dev Direct (msg.sender == t) configure + allow ROUTE1 for type 1 and ROUTE2 for type 2. Epoch += 3.
    function _configureTreasury(address t, address key) internal {
        vm.startPrank(t);
        reg.configurePolicy(_cfg(true, key, 0, TTL));
        reg.setRouteCommitment(1, ROUTE1, true);
        reg.setRouteCommitment(2, ROUTE2, true);
        vm.stopPrank();
    }

    function _grant(address t, address key, uint8 at) internal view returns (R.AgentPolicyGrant memory g) {
        g = R.AgentPolicyGrant({
            treasuryAccount: t,
            agentKey: key,
            erc8004IdentityId: 0,
            actionType: at,
            routeCommitment: at == 2 ? ROUTE2 : ROUTE1,
            maxPerIntentUsdCents: 100,
            periodLimitUsdCents: 500,
            refreshIntervalSeconds: 1 days,
            totalLimitUsdCents: 2000,
            validAfter: T0,
            validUntil: T0 + 30 days,
            policyEpoch: _epochOf(t),
            grantNonce: bytes32(uint256(1))
        });
    }

    function _intent(R.AgentPolicyGrant memory g, uint256 amount, uint256 nonce)
        internal
        view
        returns (R.AgentExecutionIntent memory)
    {
        return R.AgentExecutionIntent(
            g.treasuryAccount,
            reg.agentPolicyGrantDigest(g),
            PAYLOAD,
            amount,
            bytes32(nonce),
            uint64(block.timestamp + 600)
        );
    }

    function _bundle(R.AgentPolicyGrant memory g, uint256 amount, uint256 nonce, uint256 tPk, uint256 aPk)
        internal
        view
        returns (Bundle memory b)
    {
        b.g = g;
        b.tSig = _sign(tPk, reg.agentPolicyGrantDigest(g));
        b.i = _intent(g, amount, nonce);
        b.aSig = _sign(aPk, reg.agentExecutionIntentDigest(b.i));
    }

    function _consume(Bundle memory b) internal returns (bytes32, bytes32, uint256) {
        return reg.consumeAgentExecution(b.g, b.tSig, b.i, b.aSig);
    }

    // ------------------------------------------------------------------ admin calldata builders
    function _directCd(R.AdminAction a, bytes memory p) internal pure returns (bytes memory) {
        if (a == R.AdminAction.ConfigurePolicy) {
            return abi.encodeCall(R.configurePolicy, (abi.decode(p, (R.AgentPolicyConfigInput))));
        } else if (a == R.AdminAction.SetEnabled) {
            return abi.encodeCall(R.setEnabled, (abi.decode(p, (bool))));
        } else if (a == R.AdminAction.SetAgentKey) {
            return abi.encodeCall(R.setAgentKey, (abi.decode(p, (address))));
        } else if (a == R.AdminAction.SetRouteCommitment) {
            (uint8 at, bytes32 rc, bool al) = abi.decode(p, (uint8, bytes32, bool));
            return abi.encodeCall(R.setRouteCommitment, (at, rc, al));
        } else if (a == R.AdminAction.RevokeGrant) {
            return abi.encodeCall(R.revokeGrant, (abi.decode(p, (bytes32))));
        } else if (a == R.AdminAction.PauseAgent) {
            return abi.encodeCall(R.pauseAgent, ());
        }
        return abi.encodeCall(R.bumpPolicyEpoch, ());
    }

    function _relayCd(R.AdminAction a, bytes memory p, Env memory e) internal pure returns (bytes memory) {
        if (a == R.AdminAction.ConfigurePolicy) {
            return abi.encodeCall(
                R.configurePolicyWithSig,
                (e.t, abi.decode(p, (R.AgentPolicyConfigInput)), e.epoch, e.nonce, e.deadline, e.sig)
            );
        } else if (a == R.AdminAction.SetEnabled) {
            return abi.encodeCall(
                R.setEnabledWithSig, (e.t, abi.decode(p, (bool)), e.epoch, e.nonce, e.deadline, e.sig)
            );
        } else if (a == R.AdminAction.SetAgentKey) {
            return abi.encodeCall(
                R.setAgentKeyWithSig, (e.t, abi.decode(p, (address)), e.epoch, e.nonce, e.deadline, e.sig)
            );
        } else if (a == R.AdminAction.SetRouteCommitment) {
            return _relayRouteCd(p, e);
        } else if (a == R.AdminAction.RevokeGrant) {
            return abi.encodeCall(
                R.revokeGrantWithSig, (e.t, abi.decode(p, (bytes32)), e.epoch, e.nonce, e.deadline, e.sig)
            );
        } else if (a == R.AdminAction.PauseAgent) {
            return abi.encodeCall(R.pauseAgentWithSig, (e.t, e.epoch, e.nonce, e.deadline, e.sig));
        }
        return abi.encodeCall(R.bumpPolicyEpochWithSig, (e.t, e.epoch, e.nonce, e.deadline, e.sig));
    }

    function _relayRouteCd(bytes memory p, Env memory e) private pure returns (bytes memory) {
        (uint8 at, bytes32 rc, bool al) = abi.decode(p, (uint8, bytes32, bool));
        return abi.encodeCall(R.setRouteCommitmentWithSig, (e.t, at, rc, al, e.epoch, e.nonce, e.deadline, e.sig));
    }

    /// @dev Builds a signed relay envelope; `ownerPk` signs the manual EIP-712 admin digest.
    function _env(address t, R.AdminAction a, bytes memory p, uint256 epoch, bytes32 nonce, uint64 deadline, uint256 ownerPk)
        internal
        view
        returns (Env memory e)
    {
        e.t = t;
        e.epoch = epoch;
        e.nonce = nonce;
        e.deadline = deadline;
        e.sig = _sign(ownerPk, _mAdmin(address(reg), t, uint8(a), keccak256(p), epoch, nonce, deadline));
    }

    function _revertSel(bytes memory ret) internal pure returns (bytes4 sel) {
        if (ret.length >= 4) {
            assembly {
                sel := mload(add(ret, 0x20))
            }
        }
    }
}

/// @dev Unit-test base: deploys the registry at a fixed timestamp. No tests here.
abstract contract AgentRegTestBase is AgentRegHelpers {
    address internal treasury;
    address internal agent;
    address internal relayer = makeAddr("relayer");

    function setUp() public virtual {
        vm.warp(T0);
        reg = new R();
        treasury = vm.addr(T_PK);
        agent = vm.addr(A_PK);
    }

    address internal constant OTHER_KEY = address(0xBEEF);
    bytes32 internal constant SOME_GRANT = keccak256("some-grant");

    /// @dev Canonical sequence covering all 7 admin actions, valid in this order from epoch 0.
    function _seq(uint256 i, address key) internal pure returns (R.AdminAction a, bytes memory p) {
        if (i == 0) {
            a = R.AdminAction.ConfigurePolicy;
            p = abi.encode(_cfg(true, key, 0, TTL));
        } else if (i == 1) {
            a = R.AdminAction.SetEnabled;
            p = abi.encode(false);
        } else if (i == 2) {
            a = R.AdminAction.SetAgentKey;
            p = abi.encode(OTHER_KEY);
        } else if (i == 3) {
            a = R.AdminAction.SetRouteCommitment;
            p = abi.encode(uint8(1), ROUTE1, true);
        } else if (i == 4) {
            a = R.AdminAction.RevokeGrant;
            p = abi.encode(SOME_GRANT);
        } else if (i == 5) {
            a = R.AdminAction.PauseAgent;
            p = abi.encode();
        } else {
            a = R.AdminAction.BumpPolicyEpoch;
            p = abi.encode();
        }
    }

    /// @dev Queues expectEmit for the specific event of sequence step i followed by PolicyEpochBumped.
    function _expectAdminEvents(uint256 i, address t, address key, uint256 ep) internal {
        address r = address(reg);
        if (i == 0) {
            vm.expectEmit(true, true, false, true, r);
            emit R.AgentPolicyConfigured(t, key, 0, TTL, true, ep);
        } else if (i == 1 || i == 5) {
            vm.expectEmit(true, false, false, true, r);
            emit R.AgentEnabledSet(t, false, ep);
        } else if (i == 2) {
            vm.expectEmit(true, true, false, true, r);
            emit R.AgentKeySet(t, OTHER_KEY, ep);
        } else if (i == 3) {
            vm.expectEmit(true, true, true, true, r);
            emit R.RouteCommitmentUpdated(t, 1, ROUTE1, true, ep);
        } else if (i == 4) {
            vm.expectEmit(true, true, false, true, r);
            emit R.GrantRevoked(t, SOME_GRANT, ep);
        }
        vm.expectEmit(true, false, false, true, r);
        emit R.PolicyEpochBumped(t, ep);
    }
}

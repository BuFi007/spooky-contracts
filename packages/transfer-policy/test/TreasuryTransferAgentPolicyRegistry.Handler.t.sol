// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TreasuryTransferAgentPolicyRegistry as R} from "../src/bufi/transfer-policy/TreasuryTransferAgentPolicyRegistry.sol";
import {MockSCA} from "./helpers/AgentMocks.sol";
import {AgentRegHelpers} from "./TreasuryTransferAgentPolicyRegistry.Base.t.sol";

/// @dev Invariant handler (no tests): bounded random admin/grant/consume/replay/warp actions plus ghost state.
contract AgentRegHandler is AgentRegHelpers {
    bytes32 internal constant ROUTE3 = keccak256("route-3");
    uint256 internal constant MAX_RECS = 40;

    struct Rec {
        R.AgentPolicyGrant g;
        bytes tSig;
        bytes32 gh;
    }

    struct Used {
        uint256 recIdx;
        R.AgentExecutionIntent i;
        bytes aSig;
    }

    MockSCA public tSca;
    MockSCA public aSca;
    address[2] public treasuries; // [EOA, ERC-1271 SCA]
    address[2] public agents; // [EOA, ERC-1271 SCA]

    Rec[] internal recs;
    Used[] internal used;
    uint256 internal ctr;

    // ---- ghost state
    uint256 public successCount;
    uint256 public distinctCount;
    uint256 public freshSuccess;
    uint256 public freshFails;
    uint256 public adminOk;
    uint256 public adminFail;
    uint256 public replayAttempts;
    uint256 public crossRouteGrants;
    uint256 public revokedGrantAttempts;
    bytes32[] internal seenList;
    mapping(bytes32 => bool) public seen;
    mapping(bytes32 => uint256) public ghostTotal;
    mapping(bytes32 => mapping(uint256 => uint256)) public ghostPeriod;
    mapping(bytes32 => uint256[]) internal periodsOf;
    mapping(bytes32 => mapping(uint256 => bool)) internal periodSeen;
    mapping(address => uint256) public ghostEpoch;
    mapping(address => mapping(bytes32 => bool)) public ghostRevoked;
    uint256[3] public typeSuccess; // index = actionType
    bool public violated;
    string public firstViolation;

    constructor(R reg_) {
        reg = reg_;
        tSca = new MockSCA(vm.addr(TO_PK));
        aSca = new MockSCA(vm.addr(AO_PK));
        treasuries = [vm.addr(T_PK), address(tSca)];
        agents = [vm.addr(A_PK), address(aSca)];
    }

    // ------------------------------------------------------------------ views for the invariant contract
    function recCount() external view returns (uint256) {
        return recs.length;
    }

    function recAt(uint256 i) external view returns (R.AgentPolicyGrant memory, bytes32) {
        return (recs[i].g, recs[i].gh);
    }

    function periodCount(bytes32 gh) external view returns (uint256) {
        return periodsOf[gh].length;
    }

    function periodAt(bytes32 gh, uint256 k) external view returns (uint256) {
        return periodsOf[gh][k];
    }

    function seenCount() external view returns (uint256) {
        return seenList.length;
    }

    function seenAt(uint256 k) external view returns (bytes32) {
        return seenList[k];
    }

    function _v(string memory m) internal {
        if (!violated) {
            violated = true;
            firstViolation = m;
        }
    }

    function _ownerPk(uint256 tIdx) internal pure returns (uint256) {
        return tIdx == 0 ? T_PK : TO_PK;
    }

    function _agentPk(address key) internal view returns (uint256) {
        return key == agents[1] ? AO_PK : A_PK;
    }

    function init() external {
        for (uint256 t = 0; t < 2; t++) {
            _heal(t, t);
        }
    }

    // ------------------------------------------------------------------ admin
    function _do(uint256 tIdx, R.AdminAction act, bytes memory p, bool relayed, uint256 sigSel, uint256 relSel)
        internal
    {
        address t = treasuries[tIdx];
        uint256 before = _epochOf(t);
        bool ok;
        bytes32 nonce = bytes32(++ctr);
        if (!relayed) {
            vm.prank(t);
            (ok,) = address(reg).call(_directCd(act, p));
        } else {
            Env memory e = _relayEnv(t, tIdx, act, p, before, nonce, sigSel);
            vm.prank(address(uint160(0x1000 + (relSel % 5))));
            (ok,) = address(reg).call(_relayCd(act, p, e));
            if (!ok && reg.usedAdminNonces(t, nonce)) _v("admin nonce not rolled back on failure");
        }
        uint256 afterE = _epochOf(t);
        if (ok) {
            if (afterE != before + 1) _v("epoch did not increase by exactly 1 on success");
            ghostEpoch[t] += 1;
            adminOk++;
            if (act == R.AdminAction.RevokeGrant) ghostRevoked[t][abi.decode(p, (bytes32))] = true;
        } else {
            if (afterE != before) _v("epoch moved on failed admin action");
            adminFail++;
        }
        if (relayed && ok && sigSel % 6 < 3) _v("relay accepted with a deliberately bad envelope");
    }

    function _relayEnv(address t, uint256 tIdx, R.AdminAction act, bytes memory p, uint256 ep, bytes32 nonce, uint256 sigSel)
        internal
        view
        returns (Env memory)
    {
        uint256 m = sigSel % 6; // 0 wrong epoch, 1 wrong signer, 2 expired, 3..5 correct
        uint256 useEp = m == 0 ? ep + 1 : ep;
        uint256 pk = m == 1 ? X_PK : _ownerPk(tIdx);
        uint64 dl = m == 2 ? uint64(block.timestamp - 1) : uint64(block.timestamp + 1000);
        return _env(t, act, p, useEp, nonce, dl, pk);
    }

    function _adminParams(uint256 which, uint256 a, uint256 b) internal view returns (R.AdminAction act, bytes memory p) {
        which = which % 9;
        if (which <= 1) {
            address key = a % 11 == 0 ? address(0) : agents[b % 2];
            p = abi.encode(_cfg(a % 4 != 0, key, b % 7 == 0 ? 1 : 0, uint64(a % 13 == 0 ? 59 : 60 + (b % 3541))));
            act = R.AdminAction.ConfigurePolicy;
        } else if (which == 2) {
            act = R.AdminAction.SetEnabled;
            p = abi.encode(a % 3 != 0);
        } else if (which == 3) {
            act = R.AdminAction.SetAgentKey;
            p = abi.encode(b % 9 == 0 ? address(0) : agents[a % 2]);
        } else if (which <= 5) {
            act = R.AdminAction.SetRouteCommitment;
            uint8[6] memory ats = [uint8(1), 2, 1, 2, 0, 3];
            bytes32[3] memory rs = [ROUTE1, ROUTE2, ROUTE3];
            p = abi.encode(ats[a % 6], rs[b % 3], (a / 6) % 4 != 0);
        } else if (which == 6) {
            act = R.AdminAction.RevokeGrant;
            p = abi.encode(recs.length == 0 ? keccak256("none") : recs[b % recs.length].gh);
        } else if (which == 7) {
            act = R.AdminAction.PauseAgent;
            p = abi.encode();
        } else {
            act = R.AdminAction.BumpPolicyEpoch;
            p = abi.encode();
        }
    }

    function adminDirect(uint256 tSel, uint256 which, uint256 a, uint256 b) external {
        (R.AdminAction act, bytes memory p) = _adminParams(which, a, b);
        _do(tSel % 2, act, p, false, 0, 0);
    }

    function adminRelay(uint256 tSel, uint256 which, uint256 a, uint256 b, uint256 sigSel) external {
        (R.AdminAction act, bytes memory p) = _adminParams(which, a, b);
        _do(tSel % 2, act, p, true, sigSel, a);
    }

    function _heal(uint256 tIdx, uint256 seed) internal {
        _do(tIdx, R.AdminAction.ConfigurePolicy, abi.encode(_cfg(true, agents[seed % 2], 0, 3600)), false, 0, 0);
        _do(tIdx, R.AdminAction.SetRouteCommitment, abi.encode(uint8(1), ROUTE1, true), seed % 3 == 0, 3, seed);
        _do(tIdx, R.AdminAction.SetRouteCommitment, abi.encode(uint8(2), ROUTE2, true), seed % 5 == 0, 3, seed);
    }

    function heal(uint256 tSel, uint256 seed) external {
        _heal(tSel % 2, seed);
    }

    // ------------------------------------------------------------------ grants
    function warp(uint256 dt) external {
        vm.warp(block.timestamp + (dt % 3 days));
    }

    function _newGrant(uint256 tIdx, uint256 seed, bool natural) internal returns (uint256 idx) {
        R.AgentPolicyGrant memory g;
        g.treasuryAccount = treasuries[tIdx];
        _fillBinding(g, seed, natural);
        _fillLimits(g, seed);
        g.grantNonce = bytes32(++ctr);
        bytes32 gh = reg.agentPolicyGrantDigest(g);
        bytes memory sig = _sign(_ownerPk(tIdx), gh);
        recs.push(Rec(g, sig, gh));
        idx = recs.length - 1;
    }

    function _fillBinding(R.AgentPolicyGrant memory g, uint256 seed, bool natural) internal {
        (, address key, uint256 id,, uint256 ep) = reg.policies(g.treasuryAccount);
        g.agentKey = (!natural && seed % 5 == 0) ? agents[(seed / 5) % 2] : (key == address(0) ? agents[0] : key);
        g.erc8004IdentityId = (!natural && seed % 13 == 0) ? id + 1 : id;
        g.actionType = uint8(1 + (seed >> 1) % 2);
        g.routeCommitment = _routeFor(g.actionType, seed, natural);
        uint256[5] memory eo = [uint256(0), 0, 0, 1, 2];
        g.policyEpoch = ep + (natural ? 0 : eo[(seed >> 56) % 5]);
    }

    function _fillLimits(R.AgentPolicyGrant memory g, uint256 seed) internal view {
        g.maxPerIntentUsdCents = 1 + (seed >> 8) % 50;
        g.periodLimitUsdCents = g.maxPerIntentUsdCents + (seed >> 16) % (g.maxPerIntentUsdCents * 3);
        g.totalLimitUsdCents = g.periodLimitUsdCents + (seed >> 24) % (g.periodLimitUsdCents * 3);
        uint64[4] memory rfs = [uint64(60), 120, 600, 3600];
        g.refreshIntervalSeconds = rfs[(seed >> 32) % 4];
        g.validAfter = uint64(block.timestamp - (seed >> 40) % 50);
        g.validUntil = g.validAfter + uint64(100 + (seed >> 48) % 5 days);
        if (_tight) {
            // total cap = 1-3x the period cap, short refresh, window long enough for a multi-period burst
            g.totalLimitUsdCents = g.periodLimitUsdCents * (1 + (seed >> 24) % 3);
            g.refreshIntervalSeconds = rfs[(seed >> 32) % 3];
            g.validAfter = uint64(block.timestamp);
            g.validUntil = g.validAfter + 1 days;
        }
    }

    bool internal _tight;
    uint256 public totalCapRejects;
    uint256 public burstSuccess;

    /// @dev Creates a grant whose total cap is 1-3x its period cap, then spends near the per-intent max across
    /// many periods (vm.warp by one refresh interval each step) so the TOTAL cap is the binding constraint.
    /// Whenever the period has room but the total does not, the consume MUST be rejected.
    function spendBurst(uint256 tSel, uint256 seed) external {
        uint256 tIdx = tSel % 2;
        address t = treasuries[tIdx];
        if (!_ready(t, 1) || !_ready(t, 2)) _heal(tIdx, seed);
        _tight = true;
        uint256 ri = _newGrant(tIdx, seed, true);
        _tight = false;
        uint64 nowTs = recs[ri].g.validAfter;
        uint64 step = recs[ri].g.refreshIntervalSeconds;
        for (uint256 k = 0; k < 10; k++) {
            _burstStep(ri, seed, k, nowTs);
            nowTs += step;
            vm.warp(nowTs);
        }
    }

    function _burstStep(uint256 ri, uint256 seed, uint256 k, uint64 nowTs) internal {
        Rec storage r = recs[ri];
        uint256 amt = (seed >> (3 + k)) % 3 == 0 ? 1 + (seed >> (9 + k)) % r.g.maxPerIntentUsdCents : r.g.maxPerIntentUsdCents;
        R.AgentExecutionIntent memory i = R.AgentExecutionIntent(
            r.g.treasuryAccount, r.gh, PAYLOAD, amt, bytes32(++ctr), nowTs + 100
        );
        uint256 pIdx = (uint256(nowTs) - r.g.validAfter) / r.g.refreshIntervalSeconds;
        bool periodRoom = amt <= r.g.periodLimitUsdCents - reg.periodSpent(r.gh, pIdx);
        bool totalRoom = amt <= r.g.totalLimitUsdCents - reg.totalSpent(r.gh);
        uint256 before = successCount;
        _try(ri, i, _signIntent(r, i, false), false, false);
        bool ok = successCount == before + 1;
        if (ok) burstSuccess++;
        if (periodRoom && !totalRoom) {
            totalCapRejects++;
            if (ok) _v("consume succeeded beyond total limit");
        }
        if (periodRoom && totalRoom && !ok) _v("valid in-limit burst consume rejected");
    }

    function _routeFor(uint8 at, uint256 seed, bool natural) internal returns (bytes32) {
        bytes32 own = at == 1 ? ROUTE1 : ROUTE2;
        if (natural) return own;
        uint256 m = (seed >> 4) % 5;
        if (m == 0) {
            crossRouteGrants++;
            return at == 1 ? ROUTE2 : ROUTE1; // the OTHER action type's route
        }
        return m == 1 ? ROUTE3 : own;
    }

    function createGrant(uint256 tSel, uint256 seed) external {
        if (recs.length >= MAX_RECS) return;
        _newGrant(tSel % 2, seed, false);
    }

    // ------------------------------------------------------------------ consumption
    function _signIntent(Rec storage r, R.AgentExecutionIntent memory i, bool bad) internal view returns (bytes memory) {
        bytes32 d = reg.agentExecutionIntentDigest(i);
        return _sign(bad ? X_PK : _agentPk(r.g.agentKey), d);
    }

    function consume(uint256 gSel, uint256 amtSel, uint256 nonceSel, uint256 dlSel, uint256 sigSel) external {
        if (recs.length == 0) return;
        uint256 ri = gSel % recs.length;
        Rec storage r = recs[ri];
        R.AgentExecutionIntent memory i = R.AgentExecutionIntent(
            r.g.treasuryAccount,
            r.gh,
            PAYLOAD,
            1 + amtSel % (r.g.maxPerIntentUsdCents + 1),
            bytes32(1 + nonceSel % 4),
            uint64(block.timestamp + 100 * (dlSel % 8))
        );
        bool bad = sigSel % 10 == 0;
        _try(ri, i, _signIntent(r, i, bad), bad, false);
    }

    function consumeFresh(uint256 tSel, uint256 seed) external {
        uint256 tIdx = tSel % 2;
        address t = treasuries[tIdx];
        if (!_ready(t, 1) || !_ready(t, 2)) _heal(tIdx, seed);
        uint256 ri = _newGrant(tIdx, seed, true);
        Rec storage r = recs[ri];
        R.AgentExecutionIntent memory i = R.AgentExecutionIntent(
            t, r.gh, PAYLOAD, 1 + (seed >> 3) % r.g.maxPerIntentUsdCents, bytes32(++ctr), uint64(block.timestamp + 100)
        );
        uint256 before = successCount;
        _try(ri, i, _signIntent(r, i, false), false, true);
        if (successCount == before + 1) freshSuccess++;
        else freshFails++;
    }

    /// @dev Signs a grant for the NEXT epoch, revokes its digest (which bumps the epoch so the grant becomes
    /// epoch-current), then tries to consume it: only the revocation can stop it.
    function revokeFuture(uint256 tSel, uint256 seed) external {
        uint256 tIdx = tSel % 2;
        address t = treasuries[tIdx];
        if (!_ready(t, 1) || !_ready(t, 2)) _heal(tIdx, seed);
        uint256 ri = _newGrant(tIdx, seed, true);
        Rec storage r = recs[ri];
        r.g.policyEpoch += 1;
        r.gh = reg.agentPolicyGrantDigest(r.g);
        r.tSig = _sign(_ownerPk(tIdx), r.gh);
        _do(tIdx, R.AdminAction.RevokeGrant, abi.encode(r.gh), false, 0, 0);
        R.AgentExecutionIntent memory i = R.AgentExecutionIntent(
            t, r.gh, PAYLOAD, 1 + (seed >> 3) % r.g.maxPerIntentUsdCents, bytes32(++ctr), uint64(block.timestamp + 100)
        );
        revokedGrantAttempts++;
        _try(ri, i, _signIntent(r, i, false), false, false);
    }

    function _ready(address t, uint8 at) internal view returns (bool) {
        (bool en, address key, uint256 id, uint64 ttl,) = reg.policies(t);
        bool keyOk = key == agents[0] || key == agents[1];
        bytes32 route = at == 1 ? ROUTE1 : ROUTE2;
        return en && keyOk && id == 0 && ttl >= 300 && reg.allowedRouteCommitments(t, at, route);
    }

    function replay(uint256 sel) external {
        if (used.length == 0) return;
        Used storage u = used[sel % used.length];
        replayAttempts++;
        _try(u.recIdx, u.i, u.aSig, false, false);
    }

    function _try(uint256 ri, R.AgentExecutionIntent memory i, bytes memory aSig, bool badSig, bool fresh) internal {
        Rec storage r = recs[ri];
        bytes32 ih = reg.agentExecutionIntentDigest(i);
        bool was = seen[ih];
        bool pre = _preOk(r);
        if (ghostRevoked[r.g.treasuryAccount][r.gh]) revokedGrantAttempts++;
        vm.prank(address(uint160(0x2000 + ri % 7)));
        (bool ok, bytes memory ret) =
            address(reg).call(abi.encodeCall(R.consumeAgentExecution, (r.g, r.tSig, i, aSig)));
        if (!ok) {
            if (reg.consumedIntents(ih) != was) _v("failed consume changed consumedIntents");
            return;
        }
        _lastSig = aSig;
        _recordSuccess(ri, i, ih, was, pre, badSig, ret);
        fresh;
    }

    /// @dev Pre-state checks a successful consume must satisfy: enabled, same key/identity/epoch, route allowed
    /// for exactly this grant's action type, and not revoked.
    function _preOk(Rec storage r) internal view returns (bool) {
        address t = r.g.treasuryAccount;
        (bool en, address key, uint256 id,, uint256 ep) = reg.policies(t);
        return en && key == r.g.agentKey && id == r.g.erc8004IdentityId && ep == r.g.policyEpoch
            && reg.allowedRouteCommitments(t, r.g.actionType, r.g.routeCommitment) && !reg.revokedGrants(t, r.gh)
            && !ghostRevoked[t][r.gh];
    }

    function _recordSuccess(
        uint256 ri,
        R.AgentExecutionIntent memory i,
        bytes32 ih,
        bool was,
        bool pre,
        bool badSig,
        bytes memory ret
    ) internal {
        Rec storage r = recs[ri];
        (, , uint256 pi) = abi.decode(ret, (bytes32, bytes32, uint256));
        successCount++;
        typeSuccess[r.g.actionType]++;
        if (was) _v("replay: intent consumed twice");
        if (!pre) _v("consume succeeded although policy/epoch/route/revocation precondition failed");
        if (badSig) _v("consume succeeded with a bad agent signature");
        if (block.timestamp < r.g.validAfter || block.timestamp > r.g.validUntil) _v("consume outside grant window");
        if (i.amountUsdCents == 0 || i.amountUsdCents > r.g.maxPerIntentUsdCents) _v("amount outside bounds");
        if (block.timestamp > i.deadline) _v("consume with expired intent");
        ghostTotal[r.gh] += i.amountUsdCents;
        ghostPeriod[r.gh][pi] += i.amountUsdCents;
        if (!periodSeen[r.gh][pi]) {
            periodSeen[r.gh][pi] = true;
            periodsOf[r.gh].push(pi);
        }
        if (!seen[ih]) {
            seen[ih] = true;
            seenList.push(ih);
            distinctCount++;
            used.push(Used(ri, i, _lastSig));
        }
    }

    bytes internal _lastSig;

    function sendEth(uint256 amount) external {
        amount = 1 + amount % 1 ether;
        vm.deal(address(this), amount);
        (bool ok,) = address(reg).call{value: amount}("");
        if (ok) _v("registry accepted ETH");
        (ok,) = address(reg).call{value: amount}(abi.encodeCall(R.bumpPolicyEpoch, ()));
        if (ok) _v("registry accepted ETH on non-payable function");
    }
}

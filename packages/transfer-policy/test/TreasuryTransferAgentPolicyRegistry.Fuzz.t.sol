// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TreasuryTransferAgentPolicyRegistry as R} from "../src/bufi/transfer-policy/TreasuryTransferAgentPolicyRegistry.sol";
import {AgentRegTestBase} from "./TreasuryTransferAgentPolicyRegistry.Base.t.sol";

/// @notice Fuzz suite (>= 1000 runs each). Properties, not implementation details.
contract TreasuryTransferAgentPolicyRegistryFuzzTest is AgentRegTestBase {
    uint256 internal constant N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

    struct Model {
        uint256[16] p;
        uint256 t;
        uint256 ts;
    }

    function setUp() public override {
        super.setUp();
        _configureTreasury(treasury, agent);
    }

    // ============================================================ spend arithmetic vs reference model
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_SpendNeverExceedsLimits_MatchesModel(
        uint256 mp,
        uint256 pl,
        uint256 tl,
        uint64 rf,
        uint256[6] memory amts,
        uint32[6] memory dts
    ) public {
        R.AgentPolicyGrant memory g = _grant(treasury, agent, 1);
        g.maxPerIntentUsdCents = bound(mp, 1, 1000);
        g.periodLimitUsdCents = bound(pl, g.maxPerIntentUsdCents, 3000);
        g.totalLimitUsdCents = bound(tl, g.periodLimitUsdCents, 8000);
        g.refreshIntervalSeconds = uint64(bound(rf, 60, 100_000));
        g.validUntil = T0 + 10_000_000;
        bytes32 gh = reg.agentPolicyGrantDigest(g);
        Model memory m;
        m.ts = T0;
        for (uint256 k = 0; k < 6; k++) {
            _step(m, g, gh, k, amts[k], dts[k]);
            assertLe(m.t, g.totalLimitUsdCents);
            assertEq(reg.totalSpent(gh), m.t);
        }
    }

    function _step(Model memory m, R.AgentPolicyGrant memory g, bytes32 gh, uint256 k, uint256 amtRaw, uint256 dt)
        internal
    {
        m.ts += dt % (2 * uint256(g.refreshIntervalSeconds));
        vm.warp(m.ts);
        uint256 amt = bound(amtRaw, 0, g.maxPerIntentUsdCents + 5);
        uint256 pi = (m.ts - T0) / g.refreshIntervalSeconds;
        bool expected = amt >= 1 && amt <= g.maxPerIntentUsdCents && m.p[pi] + amt <= g.periodLimitUsdCents
            && m.t + amt <= g.totalLimitUsdCents;
        Bundle memory b = _bundle(g, amt, k + 1, T_PK, A_PK);
        try reg.consumeAgentExecution(b.g, b.tSig, b.i, b.aSig) returns (bytes32, bytes32, uint256 idx) {
            assertTrue(expected, "accepted but model says reject");
            assertEq(idx, pi);
            m.p[pi] += amt;
            m.t += amt;
        } catch {
            assertFalse(expected, "rejected but model says accept");
        }
        assertEq(reg.periodSpent(gh, pi), m.p[pi]);
        assertLe(reg.periodSpent(gh, pi), g.periodLimitUsdCents);
    }

    // ============================================================ period index
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_CurrentPeriodIndexMatchesReference(uint64 va, uint64 rf, uint64 ts) public {
        R.AgentPolicyGrant memory g = _grant(treasury, agent, 1);
        g.validAfter = va;
        g.refreshIntervalSeconds = rf;
        if (rf == 0 || ts < va) {
            vm.expectRevert(R.InvalidGrant.selector);
            reg.currentPeriodIndex(g, ts);
        } else {
            assertEq(reg.currentPeriodIndex(g, ts), (uint256(ts) - uint256(va)) / uint256(rf));
        }
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_PeriodBoundaryExact(uint64 va, uint64 rf, uint32 n) public view {
        va = uint64(bound(va, 1, type(uint32).max));
        rf = uint64(bound(rf, 60, 31_536_000));
        n = uint32(bound(n, 1, 1000));
        R.AgentPolicyGrant memory g = _grant(treasury, agent, 1);
        g.validAfter = va;
        g.refreshIntervalSeconds = rf;
        assertEq(reg.currentPeriodIndex(g, uint64(uint256(va) + uint256(n) * rf)), n);
        assertEq(reg.currentPeriodIndex(g, uint64(uint256(va) + uint256(n) * rf - 1)), n - 1);
    }

    // ============================================================ digests: determinism & field sensitivity
    function _copyG(R.AgentPolicyGrant memory g) internal pure returns (R.AgentPolicyGrant memory h) {
        h.treasuryAccount = g.treasuryAccount;
        h.agentKey = g.agentKey;
        h.erc8004IdentityId = g.erc8004IdentityId;
        h.actionType = g.actionType;
        h.routeCommitment = g.routeCommitment;
        h.maxPerIntentUsdCents = g.maxPerIntentUsdCents;
        h.periodLimitUsdCents = g.periodLimitUsdCents;
        h.refreshIntervalSeconds = g.refreshIntervalSeconds;
        h.totalLimitUsdCents = g.totalLimitUsdCents;
        h.validAfter = g.validAfter;
        h.validUntil = g.validUntil;
        h.policyEpoch = g.policyEpoch;
        h.grantNonce = g.grantNonce;
    }

    function _mutG(R.AgentPolicyGrant memory g, uint256 f) internal pure returns (R.AgentPolicyGrant memory h) {
        h = _copyG(g);
        unchecked {
            if (f == 0) h.treasuryAccount = address(uint160(h.treasuryAccount) + 1);
            else if (f == 1) h.agentKey = address(uint160(h.agentKey) + 1);
            else if (f == 2) h.erc8004IdentityId += 1;
            else if (f == 3) h.actionType += 1;
            else if (f == 4) h.routeCommitment = bytes32(uint256(h.routeCommitment) + 1);
            else if (f == 5) h.maxPerIntentUsdCents += 1;
            else if (f == 6) h.periodLimitUsdCents += 1;
            else if (f == 7) h.refreshIntervalSeconds += 1;
            else if (f == 8) h.totalLimitUsdCents += 1;
            else if (f == 9) h.validAfter += 1;
            else if (f == 10) h.validUntil += 1;
            else if (f == 11) h.policyEpoch += 1;
            else h.grantNonce = bytes32(uint256(h.grantNonce) + 1);
        }
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_GrantDigest_DeterministicManualAndFieldSensitive(R.AgentPolicyGrant memory g) public view {
        bytes32 d = reg.agentPolicyGrantDigest(g);
        assertEq(d, reg.agentPolicyGrantDigest(g), "deterministic");
        assertEq(d, _mGrant(address(reg), g), "matches manual EIP-712");
        for (uint256 f = 0; f < 13; f++) {
            assertNotEq(reg.agentPolicyGrantDigest(_mutG(g, f)), d, "field not bound by digest");
        }
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_IntentDigest_DeterministicManualAndFieldSensitive(R.AgentExecutionIntent memory i) public view {
        bytes32 d = reg.agentExecutionIntentDigest(i);
        assertEq(d, reg.agentExecutionIntentDigest(i));
        assertEq(d, _mIntent(address(reg), i));
        unchecked {
            R.AgentExecutionIntent memory h = R.AgentExecutionIntent(
                address(uint160(i.treasuryAccount) + 1), i.grantHash, i.payloadCommitment, i.amountUsdCents, i.intentNonce, i.deadline
            );
            assertNotEq(reg.agentExecutionIntentDigest(h), d, "treasury");
            h = R.AgentExecutionIntent(
                i.treasuryAccount, bytes32(uint256(i.grantHash) + 1), i.payloadCommitment, i.amountUsdCents, i.intentNonce, i.deadline
            );
            assertNotEq(reg.agentExecutionIntentDigest(h), d, "grantHash");
            h = R.AgentExecutionIntent(
                i.treasuryAccount, i.grantHash, bytes32(uint256(i.payloadCommitment) + 1), i.amountUsdCents, i.intentNonce, i.deadline
            );
            assertNotEq(reg.agentExecutionIntentDigest(h), d, "payload");
            h = R.AgentExecutionIntent(
                i.treasuryAccount, i.grantHash, i.payloadCommitment, i.amountUsdCents + 1, i.intentNonce, i.deadline
            );
            assertNotEq(reg.agentExecutionIntentDigest(h), d, "amount");
            h = R.AgentExecutionIntent(
                i.treasuryAccount, i.grantHash, i.payloadCommitment, i.amountUsdCents, bytes32(uint256(i.intentNonce) + 1), i.deadline
            );
            assertNotEq(reg.agentExecutionIntentDigest(h), d, "nonce");
            h = R.AgentExecutionIntent(
                i.treasuryAccount, i.grantHash, i.payloadCommitment, i.amountUsdCents, i.intentNonce, i.deadline + 1
            );
            assertNotEq(reg.agentExecutionIntentDigest(h), d, "deadline");
        }
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_AdminDigest_DeterministicManualAndFieldSensitive(
        address t,
        uint8 actionRaw,
        bytes32 ph,
        uint256 ep,
        bytes32 nonce,
        uint64 dl
    ) public view {
        R.AdminAction a = R.AdminAction(bound(actionRaw, 0, 6));
        R.AgentPolicyAdminAuthorization memory au = R.AgentPolicyAdminAuthorization(t, a, ph, ep, nonce, dl);
        bytes32 d = reg.agentPolicyAdminDigest(au);
        assertEq(d, reg.agentPolicyAdminDigest(au));
        assertEq(d, _mAdmin(address(reg), t, uint8(a), ph, ep, nonce, dl));
        unchecked {
            au.treasuryAccount = address(uint160(t) + 1);
            assertNotEq(reg.agentPolicyAdminDigest(au), d, "treasury");
            au.treasuryAccount = t;
            au.action = R.AdminAction((uint8(a) + 1) % 7);
            assertNotEq(reg.agentPolicyAdminDigest(au), d, "action");
            au.action = a;
            au.paramsHash = bytes32(uint256(ph) + 1);
            assertNotEq(reg.agentPolicyAdminDigest(au), d, "paramsHash");
            au.paramsHash = ph;
            au.policyEpoch = ep + 1;
            assertNotEq(reg.agentPolicyAdminDigest(au), d, "epoch");
            au.policyEpoch = ep;
            au.nonce = bytes32(uint256(nonce) + 1);
            assertNotEq(reg.agentPolicyAdminDigest(au), d, "nonce");
            au.nonce = nonce;
            au.deadline = dl + 1;
            assertNotEq(reg.agentPolicyAdminDigest(au), d, "deadline");
        }
    }

    // ============================================================ random grant combos accepted iff constraints hold
    struct FG {
        uint8 atSel;
        uint8 atRaw;
        uint256 mp;
        uint256 pl;
        uint256 tl;
        uint8 rfSel;
        uint8 vaSel;
        uint8 vuSel;
        uint8 zr;
        uint8 zn;
        uint8 keySel;
    }

    function _build(FG memory f) internal view returns (R.AgentPolicyGrant memory g) {
        uint8[10] memory ats = [uint8(1), 2, 1, 2, 1, 2, 0, 3, 255, f.atRaw];
        uint64[12] memory rfs = [uint64(60), 61, 31_535_999, 31_536_000, 86_400, 3600, 7200, 120, 59, 0, 31_536_001, 1];
        uint64[6] memory vas = [T0, T0, T0 - 1, T0 - 100, 0, T0 + 1];
        uint8 at = ats[f.atSel % 10];
        g = _grant(treasury, agent, 1);
        g.actionType = at;
        g.routeCommitment = f.zr % 8 == 0 ? bytes32(0) : (at == 2 ? ROUTE2 : ROUTE1);
        g.grantNonce = f.zn % 8 == 0 ? bytes32(0) : bytes32(uint256(1));
        g.maxPerIntentUsdCents = bound(f.mp, 0, 8);
        // mostly ordered limits, sometimes arbitrary
        g.periodLimitUsdCents =
            f.pl % 4 != 0 ? g.maxPerIntentUsdCents + bound(f.pl, 0, 3) : bound(f.pl, 0, 10);
        g.totalLimitUsdCents =
            f.tl % 4 != 0 ? g.periodLimitUsdCents + bound(f.tl, 0, 3) : bound(f.tl, 0, 12);
        g.refreshIntervalSeconds = rfs[f.rfSel % 12];
        g.validAfter = vas[f.vaSel % 6];
        uint64[8] memory vus = [T0 + 1 days, T0 + 1 days, T0 + 1 days, g.validAfter + 1, g.validAfter, T0, T0 - 1, 0];
        g.validUntil = vus[f.vuSel % 8];
        address[6] memory keys = [agent, agent, agent, agent, address(0), treasury];
        g.agentKey = keys[f.keySel % 6];
    }

    function _expectedAccept(R.AgentPolicyGrant memory g) internal view returns (bool) {
        bool shape = (g.actionType == 1 || g.actionType == 2) && g.routeCommitment != 0 && g.grantNonce != 0
            && g.agentKey != address(0) && g.agentKey != g.treasuryAccount && g.maxPerIntentUsdCents >= 1
            && g.maxPerIntentUsdCents <= g.periodLimitUsdCents && g.periodLimitUsdCents <= g.totalLimitUsdCents
            && g.refreshIntervalSeconds >= 60 && g.refreshIntervalSeconds <= 31_536_000 && g.validAfter != 0
            && g.validUntil > g.validAfter;
        return shape && g.validAfter <= block.timestamp && block.timestamp <= g.validUntil;
    }

    /// forge-config: default.fuzz.runs = 2000
    function testFuzz_RandomGrantAcceptedIffConstraintsHold(FG memory f) public view {
        R.AgentPolicyGrant memory g = _build(f);
        R.AgentExecutionIntent memory i = _intent(g, 1, 1);
        bytes memory tSig = _sign(T_PK, reg.agentPolicyGrantDigest(g));
        bytes memory aSig = _sign(A_PK, reg.agentExecutionIntentDigest(i));
        bool expected = _expectedAccept(g);
        try reg.verifyAgentExecution(g, tSig, i, aSig) {
            assertTrue(expected, "accepted an invalid grant");
        } catch {
            assertFalse(expected, "rejected a valid grant");
        }
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_ActionType_OnlyOneAndTwoAccepted(uint8 at) public {
        vm.prank(treasury);
        (bool ok,) = address(reg).call(abi.encodeCall(R.setRouteCommitment, (at, ROUTE1, true)));
        assertEq(ok, at == 1 || at == 2);

        R.AgentPolicyGrant memory g = _grant(treasury, agent, at); // reads the post-call epoch
        g.routeCommitment = ROUTE1;
        R.AgentExecutionIntent memory i = _intent(g, 1, 1);
        bytes memory tSig = _sign(T_PK, reg.agentPolicyGrantDigest(g));
        bytes memory aSig = _sign(A_PK, reg.agentExecutionIntentDigest(i));
        try reg.verifyAgentExecution(g, tSig, i, aSig) {
            assertTrue(at == 1 || at == 2);
        } catch {
            // only invalid if not a supported action OR (valid action but route unauthorised for that type)
            assertTrue(at != 1 && at != 2 || !reg.allowedRouteCommitments(treasury, at, ROUTE1));
        }
    }

    // ============================================================ deadlines & TTL
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_IntentDeadlineAndTtlBoundaries(uint64 ttlRaw, uint8 mode, uint64 raw) public {
        uint64 ttl = uint64(bound(ttlRaw, 60, 86_400));
        vm.prank(treasury);
        reg.configurePolicy(_cfg(true, agent, 0, ttl));
        vm.prank(treasury);
        reg.setRouteCommitment(1, ROUTE1, true);
        uint64 dl;
        if (mode % 3 == 0) dl = raw;
        else if (mode % 3 == 1) dl = uint64(block.timestamp - bound(raw, 0, 1000));
        else dl = uint64(block.timestamp + bound(raw, 0, uint256(ttl) * 2));

        R.AgentPolicyGrant memory g = _grant(treasury, agent, 1);
        R.AgentExecutionIntent memory i = _intent(g, 1, 1);
        i.deadline = dl;
        bytes memory tSig = _sign(T_PK, reg.agentPolicyGrantDigest(g));
        bytes memory aSig = _sign(A_PK, reg.agentExecutionIntentDigest(i));
        (bool ok, bytes memory ret) =
            address(reg).staticcall(abi.encodeCall(R.verifyAgentExecution, (g, tSig, i, aSig)));
        if (dl < block.timestamp) {
            assertFalse(ok);
            assertEq(ret, abi.encodeWithSelector(R.IntentExpired.selector, dl));
        } else if (uint256(dl) - block.timestamp > ttl) {
            assertFalse(ok);
            assertEq(ret, abi.encodeWithSelector(R.IntentTtlExceeded.selector, ttl));
        } else {
            assertTrue(ok);
        }
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_AdminRelayDeadline(uint64 dl, uint64 warpBy) public {
        warpBy = uint64(bound(warpBy, 0, 1_000_000));
        bytes32 n = bytes32(uint256(1));
        uint256 ep = _epochOf(treasury);
        Env memory e = _env(treasury, R.AdminAction.BumpPolicyEpoch, "", ep, n, dl, T_PK);
        vm.warp(block.timestamp + warpBy);
        (bool ok, bytes memory ret) = address(reg).call(_relayCd(R.AdminAction.BumpPolicyEpoch, "", e));
        if (block.timestamp > dl) {
            assertFalse(ok);
            assertEq(ret, abi.encodeWithSelector(R.AdminAuthorizationExpired.selector));
        } else {
            assertTrue(ok);
            assertEq(_epochOf(treasury), ep + 1);
        }
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_ConfigureAcceptedIffValid(bool enabled, uint8 keySel, uint256 id, uint64 ttl) public {
        address[3] memory keys = [agent, address(0), treasury];
        address key = keys[keySel % 3];
        ttl = uint64(bound(ttl, 0, 100_000));
        uint256 e0 = _epochOf(treasury);
        vm.prank(treasury);
        (bool ok,) = address(reg).call(_directCd(R.AdminAction.ConfigurePolicy, abi.encode(_cfg(enabled, key, id, ttl))));
        bool valid = ttl >= 60 && ttl <= 86_400 && key != treasury && !(enabled && key == address(0));
        assertEq(ok, valid);
        assertEq(_epochOf(treasury), valid ? e0 + 1 : e0);
    }

    // ============================================================ cross-actionType routes
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_RouteNonInterchangeableAcrossActionTypes(bytes32 route, bool allowForType1) public {
        vm.assume(route != ROUTE1 && route != ROUTE2 && route != bytes32(0));
        uint8 allowed = allowForType1 ? 1 : 2;
        uint8 other = allowForType1 ? 2 : 1;
        vm.prank(treasury);
        reg.setRouteCommitment(allowed, route, true);
        assertTrue(reg.allowedRouteCommitments(treasury, allowed, route));
        assertFalse(reg.allowedRouteCommitments(treasury, other, route));

        R.AgentPolicyGrant memory g = _grant(treasury, agent, other);
        g.routeCommitment = route;
        R.AgentExecutionIntent memory i = _intent(g, 1, 1);
        vm.expectRevert(abi.encodeWithSelector(R.RouteNotAllowed.selector, other, route));
        reg.verifyAgentExecution(g, "", i, "");

        // the matching type accepts it
        R.AgentPolicyGrant memory ok = _grant(treasury, agent, allowed);
        ok.routeCommitment = route;
        Bundle memory b = _bundle(ok, 1, 1, T_PK, A_PK);
        reg.verifyAgentExecution(b.g, b.tSig, b.i, b.aSig);
    }

    // ============================================================ signature malleability
    function _flipHighS(bytes memory sig) internal pure returns (bytes memory) {
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := mload(add(sig, 0x20))
            s := mload(add(sig, 0x40))
            v := byte(0, mload(add(sig, 0x60)))
        }
        return abi.encodePacked(r, bytes32(N - uint256(s)), v == 27 ? uint8(28) : uint8(27));
    }

    function _relayWith(address t, bytes memory sig) internal returns (bool ok, bytes memory ret) {
        (ok, ret) = address(reg).call(
            abi.encodeCall(R.bumpPolicyEpochWithSig, (t, 0, bytes32(uint256(1)), T0 + 100, sig))
        );
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_AdminSig_HighS_BadV_BadLength_Rejected(uint256 pkRaw, uint8 vBad, bytes memory junk) public {
        uint256 pk = bound(pkRaw, 1, N - 1);
        address t = vm.addr(pk);
        vm.assume(t.code.length == 0 && t != treasury);
        bytes32 d = _mAdmin(address(reg), t, 6, keccak256(""), 0, bytes32(uint256(1)), T0 + 100);
        bytes memory good = _sign(pk, d);

        bool ok;
        bytes memory ret;
        (ok, ret) = _relayWith(t, _flipHighS(good)); // malleated twin
        assertFalse(ok, "high-s accepted");
        assertEq(_revertSel(ret), R.InvalidSignature.selector);

        bytes memory wrongV = bytes.concat(good);
        if (vBad == 27 || vBad == 28) vBad = 0;
        wrongV[64] = bytes1(vBad);
        (ok, ret) = _relayWith(t, wrongV);
        assertFalse(ok, "bad v accepted");
        assertEq(_revertSel(ret), R.InvalidSignature.selector);

        if (junk.length != 65) {
            (ok, ret) = _relayWith(t, junk);
            assertFalse(ok, "wrong-length signature accepted");
            assertEq(_revertSel(ret), R.InvalidSignature.selector);
        }
        (ok, ret) = _relayWith(t, bytes.concat(good, hex"00"));
        assertFalse(ok, "trailing byte accepted");
        assertEq(_revertSel(ret), R.InvalidSignature.selector);

        (ok,) = _relayWith(t, good); // positive control
        assertTrue(ok);
        assertEq(_epochOf(t), 1);
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_GrantAndIntentSig_Malleability(uint8 which) public {
        Bundle memory b = _bundle(_grant(treasury, agent, 1), 5, 1, T_PK, A_PK);
        bytes32 gh = reg.agentPolicyGrantDigest(b.g);
        bytes32 ih = reg.agentExecutionIntentDigest(b.i);
        if (which % 2 == 0) {
            b.tSig = _flipHighS(b.tSig);
            vm.expectRevert(abi.encodeWithSelector(R.InvalidTreasurySignature.selector, treasury, gh));
        } else {
            b.aSig = _flipHighS(b.aSig);
            vm.expectRevert(abi.encodeWithSelector(R.InvalidAgentSignature.selector, agent, ih));
        }
        reg.consumeAgentExecution(b.g, b.tSig, b.i, b.aSig);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TreasuryTransferAgentPolicyRegistry as R} from "../src/bufi/transfer-policy/TreasuryTransferAgentPolicyRegistry.sol";
import {MockSCA} from "./helpers/AgentMocks.sol";
import {AgentRegTestBase} from "./TreasuryTransferAgentPolicyRegistry.Base.t.sol";

/// @notice (3) *WithSig relays for all 7 actions, EOA and ERC-1271 treasuries.
contract TreasuryTransferAgentPolicyRegistryRelayTest is AgentRegTestBase {
    MockSCA internal tsca;
    uint64 internal constant DL = T0 + 100;

    function setUp() public override {
        super.setUp();
        tsca = new MockSCA(vm.addr(TO_PK));
    }

    function _digestOf(address t, R.AdminAction a, bytes memory p, uint256 ep, bytes32 n, uint64 dl)
        internal
        view
        returns (bytes32)
    {
        return _mAdmin(address(reg), t, uint8(a), keccak256(p), ep, n, dl);
    }

    /// @dev Alternative params of the same action (empty for param-less actions).
    function _alt(uint256 i) internal pure returns (bytes memory) {
        if (i == 0) return abi.encode(_cfg(true, address(0xCAFE), 1, TTL));
        if (i == 1) return abi.encode(true);
        if (i == 2) return abi.encode(address(0xCAFE));
        if (i == 3) return abi.encode(uint8(2), ROUTE1, true);
        if (i == 4) return abi.encode(keccak256("other-grant"));
        return "";
    }

    // ------------------------------------------------------------------ success for all 7 actions
    function _runAll(address t, uint256 ownerPk) internal {
        for (uint256 i = 0; i < 7; i++) {
            (R.AdminAction a, bytes memory p) = _seq(i, agent);
            bytes32 nonce = bytes32(i + 1);
            Env memory e = _env(t, a, p, i, nonce, DL, ownerPk);
            _expectAdminEvents(i, t, agent, i + 1);
            vm.prank(relayer);
            (bool ok, bytes memory ret) = address(reg).call(_relayCd(a, p, e));
            assertTrue(ok, string(ret));
            assertEq(_epochOf(t), i + 1);
            assertTrue(reg.usedAdminNonces(t, nonce));
        }
        (bool en, address key,, uint64 ttl,) = reg.policies(t);
        assertFalse(en); // paused at step 5
        assertEq(key, OTHER_KEY);
        assertEq(ttl, TTL);
        assertTrue(reg.allowedRouteCommitments(t, 1, ROUTE1));
        assertTrue(reg.revokedGrants(t, SOME_GRANT));
    }

    function test_RelayAllSevenActions_EOATreasury() public {
        _runAll(treasury, T_PK);
    }

    function test_RelayAllSevenActions_SCATreasury() public {
        _runAll(address(tsca), TO_PK);
    }

    // ------------------------------------------------------------------ failure suites
    function _failSuite(address t, uint256 pk) internal {
        for (uint256 i = 0; i < 7; i++) {
            (R.AdminAction a, bytes memory p) = _seq(i, agent);
            _paramsHashExact(t, pk, i, a, p);
            _wrongEpoch(t, pk, a, p);
            _expired(t, pk, a, p);
            _zeroNonce(t, pk, a, p);
            _wrongSigner(t, pk, a, p);
            assertEq(_epochOf(t), 0, "nothing mutated");
        }
    }

    function _expectFail(address t, R.AdminAction a, bytes memory p, Env memory e, bytes memory err) internal {
        bytes memory cd = _relayCd(a, p, e);
        vm.prank(relayer);
        (bool ok, bytes memory ret) = address(reg).call(cd);
        assertFalse(ok);
        assertEq(ret, err);
        assertFalse(reg.usedAdminNonces(t, e.nonce), "nonce must roll back");
    }

    function _paramsHashExact(address t, uint256 pk, uint256 i, R.AdminAction a, bytes memory p) internal {
        bytes32 n = bytes32(uint256(77));
        Env memory e = _env(t, a, p, 0, n, DL, pk); // signature covers params p
        if (i <= 4) {
            bytes memory alt = _alt(i); // submit different params with the signature for p
            bytes32 d = _digestOf(t, a, alt, 0, n, DL);
            _expectFail(t, a, alt, e, abi.encodeWithSelector(R.InvalidSignature.selector, t, d));
        } else {
            // param-less: a signature for one action never works for the other action
            R.AdminAction other = a == R.AdminAction.PauseAgent ? R.AdminAction.BumpPolicyEpoch : R.AdminAction.PauseAgent;
            bytes32 d = _digestOf(t, other, p, 0, n, DL);
            _expectFail(t, other, p, e, abi.encodeWithSelector(R.InvalidSignature.selector, t, d));
        }
    }

    function _wrongEpoch(address t, uint256 pk, R.AdminAction a, bytes memory p) internal {
        bytes32 n = bytes32(uint256(78));
        Env memory e = _env(t, a, p, 1, n, DL, pk);
        _expectFail(t, a, p, e, abi.encodeWithSelector(R.InvalidEpoch.selector, 0, 1));
    }

    function _expired(address t, uint256 pk, R.AdminAction a, bytes memory p) internal {
        bytes32 n = bytes32(uint256(79));
        Env memory e = _env(t, a, p, 0, n, T0 - 1, pk);
        _expectFail(t, a, p, e, abi.encodeWithSelector(R.AdminAuthorizationExpired.selector));
    }

    function _zeroNonce(address t, uint256 pk, R.AdminAction a, bytes memory p) internal {
        Env memory e = _env(t, a, p, 0, bytes32(0), DL, pk);
        bytes memory cd = _relayCd(a, p, e);
        vm.prank(relayer);
        (bool ok, bytes memory ret) = address(reg).call(cd);
        assertFalse(ok);
        assertEq(ret, abi.encodeWithSelector(R.InvalidAdminNonce.selector));
    }

    function _wrongSigner(address t, uint256 pk, R.AdminAction a, bytes memory p) internal {
        pk; // the correct key is intentionally unused
        bytes32 n = bytes32(uint256(80));
        Env memory e = _env(t, a, p, 0, n, DL, X_PK);
        bytes32 d = _digestOf(t, a, p, 0, n, DL);
        _expectFail(t, a, p, e, abi.encodeWithSelector(R.InvalidSignature.selector, t, d));
    }

    function test_RelayFailures_EOATreasury() public {
        _failSuite(treasury, T_PK);
    }

    function test_RelayFailures_SCATreasury() public {
        _failSuite(address(tsca), TO_PK);
    }

    // ------------------------------------------------------------------ targeted relay tests
    function test_DeadlineBoundaryExactlyNowSucceeds() public {
        Env memory e = _env(treasury, R.AdminAction.BumpPolicyEpoch, "", 0, bytes32(uint256(1)), T0, T_PK);
        reg.bumpPolicyEpochWithSig(treasury, e.epoch, e.nonce, e.deadline, e.sig);
        assertEq(_epochOf(treasury), 1);
    }

    function test_DeadlinePassedAfterWarpReverts() public {
        Env memory e = _env(treasury, R.AdminAction.BumpPolicyEpoch, "", 0, bytes32(uint256(1)), DL, T_PK);
        vm.warp(DL + 1);
        vm.expectRevert(R.AdminAuthorizationExpired.selector);
        reg.bumpPolicyEpochWithSig(treasury, e.epoch, e.nonce, e.deadline, e.sig);
    }

    function test_NonceReplayRejected_EvenAtNewEpoch() public {
        bytes32 n = bytes32(uint256(5));
        Env memory e0 = _env(treasury, R.AdminAction.BumpPolicyEpoch, "", 0, n, DL, T_PK);
        reg.bumpPolicyEpochWithSig(treasury, 0, n, DL, e0.sig);
        // identical signature replay: epoch moved on
        vm.expectRevert(abi.encodeWithSelector(R.InvalidEpoch.selector, 1, 0));
        reg.bumpPolicyEpochWithSig(treasury, 0, n, DL, e0.sig);
        // fresh signature at the new epoch but with the used nonce
        Env memory e1 = _env(treasury, R.AdminAction.BumpPolicyEpoch, "", 1, n, DL, T_PK);
        vm.expectRevert(R.InvalidAdminNonce.selector);
        reg.bumpPolicyEpochWithSig(treasury, 1, n, DL, e1.sig);
        assertEq(_epochOf(treasury), 1);
    }

    function test_NonceRollsBackWhenMutationFails_AndCanBeReused() public {
        bytes32 n = bytes32(uint256(6));
        bytes memory bad = abi.encode(address(0)); // setAgentKey(0) is invalid
        Env memory e = _env(treasury, R.AdminAction.SetAgentKey, bad, 0, n, DL, T_PK);
        vm.expectRevert(R.InvalidPolicyConfig.selector);
        reg.setAgentKeyWithSig(treasury, address(0), 0, n, DL, e.sig);
        assertFalse(reg.usedAdminNonces(treasury, n));
        assertEq(_epochOf(treasury), 0);
        // same nonce works for a valid action
        Env memory ok = _env(treasury, R.AdminAction.SetAgentKey, abi.encode(agent), 0, n, DL, T_PK);
        reg.setAgentKeyWithSig(treasury, agent, 0, n, DL, ok.sig);
        assertTrue(reg.usedAdminNonces(treasury, n));
    }

    function test_NonceRollsBackWhenSignatureInvalid() public {
        bytes32 n = bytes32(uint256(7));
        Env memory e = _env(treasury, R.AdminAction.PauseAgent, "", 0, n, DL, X_PK);
        vm.expectRevert();
        reg.pauseAgentWithSig(treasury, 0, n, DL, e.sig);
        assertFalse(reg.usedAdminNonces(treasury, n));
    }

    function test_SignatureForOneTreasuryCannotBeUsedForAnother() public {
        bytes32 n = bytes32(uint256(8));
        Env memory e = _env(treasury, R.AdminAction.BumpPolicyEpoch, "", 0, n, DL, T_PK);
        bytes32 d = _digestOf(relayer, R.AdminAction.BumpPolicyEpoch, "", 0, n, DL);
        vm.expectRevert(abi.encodeWithSelector(R.InvalidSignature.selector, relayer, d));
        reg.bumpPolicyEpochWithSig(relayer, 0, n, DL, e.sig);
    }

    function test_NoncesAreScopedPerTreasury() public {
        bytes32 n = bytes32(uint256(9));
        Env memory e1 = _env(treasury, R.AdminAction.BumpPolicyEpoch, "", 0, n, DL, T_PK);
        Env memory e2 = _env(address(tsca), R.AdminAction.BumpPolicyEpoch, "", 0, n, DL, TO_PK);
        reg.bumpPolicyEpochWithSig(treasury, 0, n, DL, e1.sig);
        reg.bumpPolicyEpochWithSig(address(tsca), 0, n, DL, e2.sig);
        assertEq(_epochOf(address(tsca)), 1);
    }

    function test_SCAWithWrongOwnerKeyRejected() public {
        bytes32 n = bytes32(uint256(10));
        Env memory e = _env(address(tsca), R.AdminAction.BumpPolicyEpoch, "", 0, n, DL, T_PK); // EOA-treasury key
        bytes32 d = _digestOf(address(tsca), R.AdminAction.BumpPolicyEpoch, "", 0, n, DL);
        vm.expectRevert(abi.encodeWithSelector(R.InvalidSignature.selector, address(tsca), d));
        reg.bumpPolicyEpochWithSig(address(tsca), 0, n, DL, e.sig);
    }

    function test_TreasuryItselfMayAlsoSubmitRelay_AndAnyThirdParty() public {
        address[3] memory callers = [treasury, relayer, address(0x1234)];
        for (uint256 k = 0; k < 3; k++) {
            Env memory e = _env(treasury, R.AdminAction.BumpPolicyEpoch, "", k, bytes32(k + 1), DL, T_PK);
            vm.prank(callers[k]);
            reg.bumpPolicyEpochWithSig(treasury, k, bytes32(k + 1), DL, e.sig);
            assertEq(_epochOf(treasury), k + 1);
        }
    }

    function test_DirectCallDoesNotBurnNonce_AndNonTreasuryDirectIsOwnPolicy() public {
        vm.prank(relayer);
        reg.bumpPolicyEpoch();
        assertEq(_epochOf(relayer), 1);
        assertEq(_epochOf(treasury), 0);
        assertFalse(reg.usedAdminNonces(relayer, bytes32(0)));
    }

    function test_WrongLengthSignaturesRejected() public {
        bytes32 n = bytes32(uint256(11));
        Env memory e = _env(treasury, R.AdminAction.BumpPolicyEpoch, "", 0, n, DL, T_PK);
        bytes memory s = e.sig;
        bytes memory short = new bytes(64);
        for (uint256 k = 0; k < 64; k++) short[k] = s[k];
        vm.expectRevert();
        reg.bumpPolicyEpochWithSig(treasury, 0, n, DL, short);
        vm.expectRevert();
        reg.bumpPolicyEpochWithSig(treasury, 0, n, DL, bytes.concat(s, hex"00"));
        vm.expectRevert();
        reg.bumpPolicyEpochWithSig(treasury, 0, n, DL, "");
    }
}

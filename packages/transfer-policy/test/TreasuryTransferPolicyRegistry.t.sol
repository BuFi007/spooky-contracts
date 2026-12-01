// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TreasuryTransferPolicyRegistry as R} from "../src/bufi/transfer-policy/TreasuryTransferPolicyRegistry.sol";
import {RegistryTestBase} from "./TreasuryTransferPolicyRegistry.Base.t.sol";

/// @dev Defaults, access control (direct paths), policy configuration, epochs and signer management.
contract TreasuryTransferPolicyRegistryTest is RegistryTestBase {
    function _bulk(uint256 start, uint256 n, uint32 w) internal pure returns (R.SignerWeightUpdate[] memory u) {
        u = new R.SignerWeightUpdate[](n);
        for (uint256 i; i < n; ++i) {
            // forge-lint: disable-next-line(unsafe-typecast)
            u[i] = R.SignerWeightUpdate(address(uint160(0x10000 + start + i)), w);
        }
    }

    function _empty() internal pure returns (R.SignerApproval[] memory) {
        return new R.SignerApproval[](0);
    }

    function _expectInvalidCfg(R.PolicyConfigInput memory c) internal {
        vm.prank(treasury);
        reg.syncSignerWeights(_one(signers[0], 1));
        uint256 e = _epoch(treasury);
        vm.expectRevert(R.InvalidPolicyConfig.selector);
        vm.prank(treasury);
        reg.configurePolicy(c);
        assertEq(_epoch(treasury), e, "failed configure must not bump epoch");
        assertFalse(_policy(treasury).enabled);
    }

    // ------------------------------------------------------------ (1) defaults

    function test_DefaultPolicyIsDisabledAndZeroed() public view {
        R.TransferPolicy memory p = _policy(treasury);
        assertFalse(p.enabled);
        assertFalse(p.allowSoloSingleSigner);
        assertFalse(p.nonUsdRequiresDualApproval);
        assertEq(p.singleMinSigners, 0);
        assertEq(p.dualMinSigners, 0);
        assertEq(p.activeSignerCount, 0);
        assertEq(p.policyEpoch, 0);
        assertEq(reg.MAX_SIGNERS(), 255);
    }

    function test_DefaultDisabledRejectsAnyTransfer() public {
        R.TransferIntent memory i = _intent(1);
        vm.expectRevert(R.PolicyDisabled.selector);
        reg.consumeTransferAuthorization(i, _empty());
        vm.expectRevert(R.PolicyDisabled.selector);
        reg.verifyTransferAuthorization(i, _empty());
        assertFalse(reg.consumedIntents(_transferDigest(i)));
    }

    function test_RegisteredSignersAndRouteButNeverEnabledStillRejects() public {
        vm.startPrank(treasury);
        reg.syncSignerWeights(_updates(1, 1));
        reg.setRouteCommitment(ROUTE, true);
        vm.stopPrank();
        R.TransferIntent memory i = _intent(1);
        R.SignerApproval[] memory a = _approvals(i, 1);
        vm.expectRevert(R.PolicyDisabled.selector);
        reg.consumeTransferAuthorization(i, a);
    }

    // ------------------------------------------------------------ (2) unauthorized callers (direct paths)

    function test_DirectCallsOnlyAdministerCallersOwnPolicy() public {
        _setup(2);
        R.TransferPolicy memory pre = _policy(treasury);
        address other = makeAddr("other");
        bytes32 evil = keccak256("evil");

        vm.startPrank(attacker);
        vm.expectRevert(R.InvalidPolicyConfig.selector);
        reg.setEnabled(true); // attacker's own policy is uninitialised
        vm.expectRevert(R.InvalidPolicyConfig.selector);
        reg.configurePolicy(_cfg()); // enabling with 0 signers
        reg.setRouteCommitment(evil, true);
        reg.syncSignerWeights(_one(other, 5));
        reg.bumpPolicyEpoch();
        reg.pauseTransfers();
        vm.stopPrank();

        R.TransferPolicy memory post = _policy(treasury);
        assertEq(post.policyEpoch, pre.policyEpoch, "treasury epoch untouched");
        assertEq(post.enabled, pre.enabled);
        assertEq(post.activeSignerCount, 2);
        assertFalse(reg.allowedRouteCommitments(treasury, evil));
        assertEq(reg.signerWeights(treasury, other), 0);
        // the attacker only touched its own policy
        assertTrue(reg.allowedRouteCommitments(attacker, evil));
        assertEq(reg.signerWeights(attacker, other), 5);
        assertEq(_epoch(attacker), 4);
    }

    function test_AttackerCannotAuthorizeTransferOnTreasuryPolicy() public {
        _setup(2);
        R.TransferIntent memory i = _intent(1);
        bytes32 d = _transferDigest(i);
        (address a, uint256 k) = makeAddrAndKey("rogue");
        R.SignerApproval[] memory ap = new R.SignerApproval[](1);
        ap[0] = R.SignerApproval(a, _sign(k, d));
        vm.expectRevert(R.UnknownSigner.selector);
        reg.consumeTransferAuthorization(i, ap);
    }

    function test_RelayedActionsSignedByWrongKeyRevertInvalidSignature() public {
        _setup(2);
        (, uint256 apk) = makeAddrAndKey("attackerKey");
        uint256 e = _epoch(treasury);
        uint64 dl = _dl();
        bytes32 n = bytes32(uint256(7));
        R.PolicyConfigInput memory c = _cfg();
        bytes memory sig = _adminSig(apk, treasury, R.AdminAction.ConfigurePolicy, abi.encode(c), e, n, dl);
        vm.expectRevert(R.InvalidSignature.selector);
        reg.configurePolicyWithSig(treasury, c, e, n, dl, sig);

        sig = _adminSig(apk, treasury, R.AdminAction.SetEnabled, abi.encode(false), e, n, dl);
        vm.expectRevert(R.InvalidSignature.selector);
        reg.setEnabledWithSig(treasury, false, e, n, dl, sig);

        sig = _adminSig(apk, treasury, R.AdminAction.SetRouteCommitment, abi.encode(ROUTE, false), e, n, dl);
        vm.expectRevert(R.InvalidSignature.selector);
        reg.setRouteCommitmentWithSig(treasury, ROUTE, false, e, n, dl, sig);

        R.SignerWeightUpdate[] memory u = _one(attacker, 9);
        sig = _adminSig(apk, treasury, R.AdminAction.SyncSignerWeights, abi.encode(u), e, n, dl);
        vm.expectRevert(R.InvalidSignature.selector);
        reg.syncSignerWeightsWithSig(treasury, u, e, n, dl, sig);

        sig = _adminSig(apk, treasury, R.AdminAction.PauseTransfers, abi.encode(), e, n, dl);
        vm.expectRevert(R.InvalidSignature.selector);
        reg.pauseTransfersWithSig(treasury, e, n, dl, sig);

        sig = _adminSig(apk, treasury, R.AdminAction.BumpPolicyEpoch, abi.encode(), e, n, dl);
        vm.expectRevert(R.InvalidSignature.selector);
        reg.bumpPolicyEpochWithSig(treasury, e, n, dl, sig);

        assertEq(_epoch(treasury), e);
        assertTrue(_policy(treasury).enabled);
        assertFalse(reg.usedAdminNonces(treasury, n), "failed relays must not burn the nonce");
    }

    // ------------------------------------------------------------ configurePolicy invariants (one by one)

    function test_Configure_RevertsWhenSingleMinSignersZero() public {
        R.PolicyConfigInput memory c = _cfg();
        c.singleMinSigners = 0;
        _expectInvalidCfg(c);
    }

    function test_Configure_RevertsWhenDualMinSignersZero() public {
        R.PolicyConfigInput memory c = _cfg();
        c.dualMinSigners = 0;
        _expectInvalidCfg(c);
    }

    function test_Configure_RevertsWhenDualMinSignersOne() public {
        R.PolicyConfigInput memory c = _cfg();
        c.dualMinSigners = 1;
        _expectInvalidCfg(c);
    }

    function test_Configure_RevertsWhenSingleMinWeightZero() public {
        R.PolicyConfigInput memory c = _cfg();
        c.singleMinWeight = 0;
        _expectInvalidCfg(c);
    }

    function test_Configure_RevertsWhenDualWeightBelowSingleWeight() public {
        R.PolicyConfigInput memory c = _cfg();
        c.singleMinWeight = 5;
        c.dualMinWeight = 4;
        _expectInvalidCfg(c);
    }

    function test_Configure_RevertsWhenTtlBelow60() public {
        R.PolicyConfigInput memory c = _cfg();
        c.maxIntentTtlSeconds = 59;
        _expectInvalidCfg(c);
    }

    function test_Configure_RevertsWhenTtlAbove86400() public {
        R.PolicyConfigInput memory c = _cfg();
        c.maxIntentTtlSeconds = 86_401;
        _expectInvalidCfg(c);
    }

    function test_Configure_EnablingWithZeroSignersReverts() public {
        uint256 e = _epoch(treasury);
        vm.expectRevert(R.InvalidPolicyConfig.selector);
        vm.prank(treasury);
        reg.configurePolicy(_cfg());
        assertEq(_epoch(treasury), e);
    }

    function test_Configure_BoundaryValuesAccepted() public {
        vm.prank(treasury);
        reg.syncSignerWeights(_one(signers[0], 1));
        R.PolicyConfigInput memory c = _cfg();
        c.maxIntentTtlSeconds = 60;
        c.dualMinWeight = c.singleMinWeight; // equal is allowed
        vm.prank(treasury);
        reg.configurePolicy(c);
        assertEq(_policy(treasury).maxIntentTtlSeconds, 60);
        c.maxIntentTtlSeconds = 86_400;
        vm.prank(treasury);
        reg.configurePolicy(c);
        assertEq(_policy(treasury).maxIntentTtlSeconds, 86_400);
    }

    function test_Configure_StoresAllFieldsAndEmitsEvents() public {
        vm.prank(treasury);
        reg.syncSignerWeights(_one(signers[0], 1)); // epoch 1
        R.PolicyConfigInput memory c = R.PolicyConfigInput(true, true, true, 2, 3, 7, 9, 1234, 42);
        vm.expectEmit(true, false, false, true, address(reg));
        emit R.PolicyConfigured(treasury, 2);
        vm.expectEmit(true, false, false, true, address(reg));
        emit R.TransfersEnabledSet(treasury, true, 2);
        vm.expectEmit(true, false, false, true, address(reg));
        emit R.PolicyEpochBumped(treasury, 2);
        vm.prank(treasury);
        reg.configurePolicy(c);
        R.TransferPolicy memory p = _policy(treasury);
        assertTrue(p.enabled);
        assertTrue(p.allowSoloSingleSigner);
        assertTrue(p.nonUsdRequiresDualApproval);
        assertEq(p.singleMinSigners, 2);
        assertEq(p.dualMinSigners, 3);
        assertEq(p.singleMinWeight, 7);
        assertEq(p.dualMinWeight, 9);
        assertEq(p.maxIntentTtlSeconds, 1234);
        assertEq(p.dualApprovalThresholdUsdCents, 42);
        assertEq(p.activeSignerCount, 1);
        assertEq(p.policyEpoch, 2);
    }

    // ------------------------------------------------------------ setEnabled / pause / epochs

    function test_SetEnabledTrueBeforeConfigureReverts() public {
        vm.startPrank(treasury);
        vm.expectRevert(R.InvalidPolicyConfig.selector);
        reg.setEnabled(true); // no signers
        reg.syncSignerWeights(_one(signers[0], 1));
        vm.expectRevert(R.InvalidPolicyConfig.selector);
        reg.setEnabled(true); // signers exist but policy never configured (singleMinWeight == 0)
        vm.stopPrank();
        assertFalse(_policy(treasury).enabled);
    }

    function test_SetEnabledToggleAfterConfigure() public {
        _setup(1);
        uint256 e = _epoch(treasury);
        vm.expectEmit(true, false, false, true, address(reg));
        emit R.TransfersEnabledSet(treasury, false, e + 1);
        vm.prank(treasury);
        reg.setEnabled(false);
        assertFalse(_policy(treasury).enabled);
        vm.expectEmit(true, false, false, true, address(reg));
        emit R.TransfersEnabledSet(treasury, true, e + 2);
        vm.prank(treasury);
        reg.setEnabled(true);
        assertTrue(_policy(treasury).enabled);
        assertEq(_epoch(treasury), e + 2);
    }

    function test_PauseTransfersDisablesBumpsEpochAndInvalidatesSignatures() public {
        _setup(2);
        R.TransferIntent memory i = _intent(1);
        R.SignerApproval[] memory a = _approvals(i, 1);
        uint256 e = _epoch(treasury);
        vm.expectEmit(true, false, false, true, address(reg));
        emit R.TransfersEnabledSet(treasury, false, e + 1);
        vm.expectEmit(true, false, false, true, address(reg));
        emit R.PolicyEpochBumped(treasury, e + 1);
        vm.prank(treasury);
        reg.pauseTransfers();
        assertFalse(_policy(treasury).enabled);
        assertEq(_epoch(treasury), e + 1);
        vm.expectRevert(R.PolicyDisabled.selector);
        reg.consumeTransferAuthorization(i, a);
        // quorum config is preserved by pausing
        assertEq(_policy(treasury).dualMinSigners, 2);
    }

    function test_EveryAdminMutationBumpsEpochByExactlyOne() public {
        _setup(1);
        uint256 e = _epoch(treasury);
        vm.startPrank(treasury);
        reg.setEnabled(false);
        assertEq(_epoch(treasury), ++e);
        reg.setEnabled(true);
        assertEq(_epoch(treasury), ++e);
        reg.setRouteCommitment(ROUTE, true); // no-op mutation still bumps
        assertEq(_epoch(treasury), ++e);
        reg.syncSignerWeights(_one(signers[1], 3));
        assertEq(_epoch(treasury), ++e);
        reg.syncSignerWeights(new R.SignerWeightUpdate[](0));
        assertEq(_epoch(treasury), ++e);
        reg.configurePolicy(_cfg());
        assertEq(_epoch(treasury), ++e);
        reg.pauseTransfers();
        assertEq(_epoch(treasury), ++e);
        vm.expectEmit(true, false, false, true, address(reg));
        emit R.PolicyEpochBumped(treasury, e + 1);
        reg.bumpPolicyEpoch();
        assertEq(_epoch(treasury), ++e);
        vm.stopPrank();
    }

    function test_BumpPolicyEpochOnlyChangesEpoch() public {
        _setup(2);
        R.TransferPolicy memory pre = _policy(treasury);
        vm.prank(treasury);
        reg.bumpPolicyEpoch();
        R.TransferPolicy memory post = _policy(treasury);
        assertEq(post.policyEpoch, pre.policyEpoch + 1);
        assertEq(post.enabled, pre.enabled);
        assertEq(post.activeSignerCount, pre.activeSignerCount);
        assertEq(post.dualApprovalThresholdUsdCents, pre.dualApprovalThresholdUsdCents);
    }

    function test_FailedMutationDoesNotBumpEpoch() public {
        _setup(1);
        uint256 e = _epoch(treasury);
        vm.startPrank(treasury);
        vm.expectRevert(R.ZeroCommitment.selector);
        reg.setRouteCommitment(bytes32(0), true);
        vm.expectRevert(R.ZeroAddress.selector);
        reg.syncSignerWeights(_one(address(0), 1));
        vm.stopPrank();
        assertEq(_epoch(treasury), e);
    }

    // ------------------------------------------------------------ routes

    function test_SetRouteCommitmentAllowsRevokesAndEmits() public {
        bytes32 r = keccak256("r2");
        vm.expectEmit(true, true, false, true, address(reg));
        emit R.RouteCommitmentUpdated(treasury, r, true, 1);
        vm.prank(treasury);
        reg.setRouteCommitment(r, true);
        assertTrue(reg.allowedRouteCommitments(treasury, r));
        vm.expectEmit(true, true, false, true, address(reg));
        emit R.RouteCommitmentUpdated(treasury, r, false, 2);
        vm.prank(treasury);
        reg.setRouteCommitment(r, false);
        assertFalse(reg.allowedRouteCommitments(treasury, r));
    }

    // ------------------------------------------------------------ signer management

    function test_SyncAddsUpdatesAndRemovesSignersAndEmits() public {
        vm.prank(treasury);
        reg.syncSignerWeights(_updates(2, 0)); // zero weights on unknown signers: no-op (epoch -> 1)
        assertEq(_policy(treasury).activeSignerCount, 0);
        R.SignerWeightUpdate[] memory u = new R.SignerWeightUpdate[](2);
        u[0] = R.SignerWeightUpdate(signers[0], 3);
        u[1] = R.SignerWeightUpdate(signers[1], 4);
        vm.expectEmit(true, true, false, true, address(reg));
        emit R.SignerWeightUpdated(treasury, signers[0], 3, 2);
        vm.expectEmit(true, true, false, true, address(reg));
        emit R.SignerWeightUpdated(treasury, signers[1], 4, 2);
        vm.prank(treasury);
        reg.syncSignerWeights(u);
        assertEq(_policy(treasury).activeSignerCount, 2);
        assertEq(reg.signerWeights(treasury, signers[1]), 4);
        // update weight: count unchanged
        vm.prank(treasury);
        reg.syncSignerWeights(_one(signers[0], 10));
        assertEq(_policy(treasury).activeSignerCount, 2);
        assertEq(reg.signerWeights(treasury, signers[0]), 10);
        // remove one
        vm.prank(treasury);
        reg.syncSignerWeights(_one(signers[0], 0));
        assertEq(_policy(treasury).activeSignerCount, 1);
        // removing an unknown signer is a no-op for the count
        vm.prank(treasury);
        reg.syncSignerWeights(_one(signers[5], 0));
        assertEq(_policy(treasury).activeSignerCount, 1);
    }

    function test_SyncRejectsZeroAddressAndTreasurySigner() public {
        vm.startPrank(treasury);
        vm.expectRevert(R.ZeroAddress.selector);
        reg.syncSignerWeights(_one(address(0), 1));
        vm.expectRevert(R.InvalidPolicyConfig.selector);
        reg.syncSignerWeights(_one(treasury, 1));
        vm.stopPrank();
    }

    function test_SyncRejectsDuplicateAndUnsortedBatchesAtomically() public {
        R.SignerWeightUpdate[] memory u = new R.SignerWeightUpdate[](2);
        u[0] = R.SignerWeightUpdate(signers[0], 1);
        u[1] = R.SignerWeightUpdate(signers[0], 2);
        vm.prank(treasury);
        vm.expectRevert(R.DuplicateOrUnsortedSigners.selector);
        reg.syncSignerWeights(u);
        u[0] = R.SignerWeightUpdate(signers[1], 1);
        u[1] = R.SignerWeightUpdate(signers[0], 1);
        vm.prank(treasury);
        vm.expectRevert(R.DuplicateOrUnsortedSigners.selector);
        reg.syncSignerWeights(u);
        assertEq(reg.signerWeights(treasury, signers[1]), 0, "reverted batch must leave no partial writes");
        assertEq(_policy(treasury).activeSignerCount, 0);
    }

    function test_SyncRejectsMoreThan255UpdatesInBatch() public {
        vm.prank(treasury);
        vm.expectRevert(R.TooManySigners.selector);
        reg.syncSignerWeights(_bulk(0, 256, 1));
    }

    function test_SyncAllows255SignersButNot256thAcrossCalls() public {
        vm.startPrank(treasury);
        reg.syncSignerWeights(_bulk(0, 255, 1));
        assertEq(_policy(treasury).activeSignerCount, 255);
        vm.expectRevert(R.TooManySigners.selector);
        reg.syncSignerWeights(_bulk(255, 1, 1));
        // atomic replacement at the cap: remove one and add one in the same batch
        R.SignerWeightUpdate[] memory u = new R.SignerWeightUpdate[](2);
        u[0] = R.SignerWeightUpdate(address(uint160(0x10000)), 0);
        u[1] = R.SignerWeightUpdate(address(uint160(0x10000 + 255)), 1);
        reg.syncSignerWeights(u);
        vm.stopPrank();
        assertEq(_policy(treasury).activeSignerCount, 255);
        assertEq(reg.signerWeights(treasury, address(uint160(0x10000))), 0);
        assertEq(reg.signerWeights(treasury, address(uint160(0x10000 + 255))), 1);
    }

    function test_RemovingLastSignerAutoDisablesAndAddingDoesNotReEnable() public {
        _setup(1);
        uint256 e = _epoch(treasury);
        vm.expectEmit(true, true, false, true, address(reg));
        emit R.SignerWeightUpdated(treasury, signers[0], 0, e + 1);
        vm.expectEmit(true, false, false, true, address(reg));
        emit R.TransfersEnabledSet(treasury, false, e + 1);
        vm.expectEmit(true, false, false, true, address(reg));
        emit R.PolicyEpochBumped(treasury, e + 1);
        vm.prank(treasury);
        reg.syncSignerWeights(_one(signers[0], 0));
        assertFalse(_policy(treasury).enabled);
        assertEq(_policy(treasury).activeSignerCount, 0);
        vm.prank(treasury);
        reg.syncSignerWeights(_one(signers[1], 1));
        assertFalse(_policy(treasury).enabled, "adding a signer must not re-enable");
    }

    function test_RemovingOneOfTwoSignersKeepsPolicyEnabled() public {
        _setup(2);
        vm.prank(treasury);
        reg.syncSignerWeights(_one(signers[0], 0));
        assertTrue(_policy(treasury).enabled);
        assertEq(_policy(treasury).activeSignerCount, 1);
    }

    // ------------------------------------------------------------ zero-value rejections

    function test_ZeroCommitmentAndZeroAddressRejections() public {
        vm.prank(treasury);
        vm.expectRevert(R.ZeroCommitment.selector);
        reg.setRouteCommitment(bytes32(0), true);

        R.TransferIntent memory i = _intent(1);
        i.treasuryAccount = address(0);
        vm.expectRevert(R.ZeroAddress.selector);
        reg.verifyTransferAuthorization(i, _empty());
        i = _intent(1);
        i.routeCommitment = bytes32(0);
        vm.expectRevert(R.ZeroCommitment.selector);
        reg.verifyTransferAuthorization(i, _empty());
        i = _intent(1);
        i.payloadCommitment = bytes32(0);
        vm.expectRevert(R.ZeroCommitment.selector);
        reg.consumeTransferAuthorization(i, _empty());

        vm.expectRevert(R.ZeroAddress.selector);
        reg.setEnabledWithSig(address(0), true, 0, bytes32(0), _dl(), "");
        vm.expectRevert(R.ZeroAddress.selector);
        reg.bumpPolicyEpochWithSig(address(0), 0, bytes32(0), _dl(), "");
    }

    function test_RelayedSetRouteCommitmentZeroCommitmentReverts() public {
        uint256 e = _epoch(treasury);
        bytes32 n = bytes32(uint256(1));
        uint64 dl = _dl();
        bytes memory sig =
            _adminSig(treasuryPk, treasury, R.AdminAction.SetRouteCommitment, abi.encode(bytes32(0), true), e, n, dl);
        vm.expectRevert(R.ZeroCommitment.selector);
        reg.setRouteCommitmentWithSig(treasury, bytes32(0), true, e, n, dl, sig);
        assertFalse(reg.usedAdminNonces(treasury, n), "nonce burn rolls back on failure");
    }

    // ------------------------------------------------------------ digests / constants

    function test_TransferDigestMatchesIndependentEip712Computation() public {
        _setup(1);
        R.TransferIntent memory i = _intent(777, true, keccak256("nonce"));
        assertEq(reg.transferIntentDigest(i), _transferDigest(i));
        i.amountUsdCents = 778;
        assertEq(reg.transferIntentDigest(i), _transferDigest(i));
        assertEq(reg.TRANSFER_INTENT_TYPEHASH(), TRANSFER_TYPEHASH);
    }

    function test_AdminDigestMatchesIndependentEip712Computation() public view {
        R.PolicyAdminAuthorization memory a;
        a.treasuryAccount = treasury;
        a.action = R.AdminAction.SyncSignerWeights;
        a.paramsHash = keccak256("params");
        a.policyEpoch = 9;
        a.nonce = keccak256("n");
        a.deadline = 123_456;
        bytes32 expected = keccak256(
            abi.encodePacked(
                "\x19\x01",
                _domainSeparator(),
                keccak256(abi.encode(ADMIN_TYPEHASH, treasury, uint8(3), a.paramsHash, uint256(9), a.nonce, uint64(123_456)))
            )
        );
        assertEq(reg.policyAdminAuthorizationDigest(a), expected);
        assertEq(reg.POLICY_ADMIN_AUTHORIZATION_TYPEHASH(), ADMIN_TYPEHASH);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TreasuryTransferPolicyRegistry as R} from "../src/bufi/transfer-policy/TreasuryTransferPolicyRegistry.sol";
import {RegistryTestBase} from "./TreasuryTransferPolicyRegistry.Base.t.sol";

/// @dev Fuzz tests across amounts, thresholds, weights, signer counts and policy configs.
contract TreasuryTransferPolicyRegistryFuzzTest is RegistryTestBase {
    struct Scenario {
        uint256 amount;
        uint256 threshold;
        uint8 n; // registered signers
        uint8 k; // approvals supplied
        uint32 w; // weight of every signer
        uint32 sMinW;
        uint32 dMinW;
        uint8 sMinS;
        uint8 dMinS;
        bool solo;
        bool nonUsdRule;
        bool isNonUsd;
    }

    /// @dev Cheap deterministic sorted signer addresses for large-count tests.
    function _bulk(uint256 n, uint32 w) internal pure returns (R.SignerWeightUpdate[] memory u) {
        u = new R.SignerWeightUpdate[](n);
        for (uint256 i; i < n; ++i) {
            // forge-lint: disable-next-line(unsafe-typecast)
            u[i] = R.SignerWeightUpdate(address(uint160(0x20000 + i)), w);
        }
    }

    function _run(Scenario memory s) internal {
        R.PolicyConfigInput memory c = _cfg();
        c.allowSoloSingleSigner = s.solo;
        c.nonUsdRequiresDualApproval = s.nonUsdRule;
        c.singleMinSigners = s.sMinS;
        c.dualMinSigners = s.dMinS;
        c.singleMinWeight = s.sMinW;
        c.dualMinWeight = s.dMinW;
        c.dualApprovalThresholdUsdCents = s.threshold;
        _setup(s.n, s.w, c);

        R.TransferIntent memory i = _intent(s.amount, s.isNonUsd, bytes32(uint256(1)));
        R.SignerApproval[] memory a = _approvals(i, s.k);

        bool needsDual = s.amount >= s.threshold || (s.isNonUsd && s.nonUsdRule);
        bool solo = needsDual && s.solo && s.n == 1;
        uint256 reqSigners = needsDual && !solo ? s.dMinS : s.sMinS;
        uint256 reqWeight = needsDual && !solo ? s.dMinW : s.sMinW;
        uint256 got = uint256(s.k) * s.w;

        if (s.k >= reqSigners && got >= reqWeight) {
            (bytes32 h, uint32 cw, uint8 ds, bool su) = _consume(i, a);
            assertEq(cw, got);
            assertEq(ds, s.k);
            assertEq(su, solo);
            assertTrue(reg.consumedIntents(h));
        } else {
            vm.expectRevert(R.QuorumNotMet.selector);
            reg.verifyTransferAuthorization(i, a);
        }
    }

    function testFuzz_QuorumMatchesReferenceModel(
        uint256 amount,
        uint256 threshold,
        uint256 seed,
        uint8 n,
        uint8 k,
        uint32 w,
        uint32 sMinW,
        uint32 dExtra,
        bool isNonUsd
    ) public {
        Scenario memory s;
        s.threshold = bound(threshold, 0, 2_000_000);
        uint256 mode = seed % 4; // bias amounts onto the threshold boundary
        if (mode == 0) s.amount = s.threshold;
        else if (mode == 1) s.amount = s.threshold == 0 ? 0 : s.threshold - 1;
        else if (mode == 2) s.amount = s.threshold + 1;
        else s.amount = bound(amount, 0, 2_000_000);
        s.n = uint8(bound(n, 1, 8));
        s.k = uint8(bound(k, 1, s.n));
        s.w = uint32(bound(w, 1, 1000));
        s.sMinW = uint32(bound(sMinW, 1, 3000));
        s.dMinW = s.sMinW + uint32(bound(dExtra, 0, 3000));
        s.sMinS = uint8(1 + ((seed >> 8) % 3));
        s.dMinS = uint8(2 + ((seed >> 16) % 4));
        s.solo = ((seed >> 24) & 1) == 1;
        s.nonUsdRule = ((seed >> 25) & 1) == 1;
        s.isNonUsd = isNonUsd;
        _run(s);
    }

    function testFuzz_FullRangeAmountAndThresholdDecideDualApproval(uint256 amount, uint256 threshold) public {
        R.PolicyConfigInput memory c = _cfg();
        c.dualApprovalThresholdUsdCents = threshold;
        _setup(2, 1, c);
        R.TransferIntent memory i = _intent(amount);
        if (amount >= threshold) {
            vm.expectRevert(R.QuorumNotMet.selector);
            reg.verifyTransferAuthorization(i, _approvals(i, 1));
            (,, uint8 n,) = reg.verifyTransferAuthorization(i, _approvals(i, 2));
            assertEq(n, 2);
        } else {
            (,, uint8 n,) = reg.verifyTransferAuthorization(i, _approvals(i, 1));
            assertEq(n, 1);
        }
    }

    function testFuzz_WeightSumOverflowIsDetected(uint32 w0, uint32 w1, uint32 w2) public {
        uint32[3] memory ws = [uint32(bound(w0, 1, type(uint32).max)), uint32(bound(w1, 1, type(uint32).max)), 0];
        ws[2] = uint32(bound(w2, 1, type(uint32).max));
        R.SignerWeightUpdate[] memory u = new R.SignerWeightUpdate[](3);
        for (uint256 j; j < 3; ++j) {
            u[j] = R.SignerWeightUpdate(signers[j], ws[j]);
        }
        vm.startPrank(treasury);
        reg.syncSignerWeights(u);
        reg.setRouteCommitment(ROUTE, true);
        reg.configurePolicy(_cfg());
        vm.stopPrank();

        R.TransferIntent memory i = _intent(1); // below threshold: single-approval quorum (weight >= 1)
        R.SignerApproval[] memory a = _approvals(i, 3);
        uint256 sum = uint256(ws[0]) + ws[1] + ws[2];
        if (sum > type(uint32).max) {
            vm.expectRevert(R.WeightOverflow.selector);
            reg.verifyTransferAuthorization(i, a);
        } else {
            (, uint32 collected,,) = reg.verifyTransferAuthorization(i, a);
            assertEq(collected, sum);
        }
    }

    function testFuzz_ConfigInvariantsMatchInvalidPolicyConfig(R.PolicyConfigInput memory c) public {
        c.singleMinSigners = uint8(bound(c.singleMinSigners, 0, 3));
        c.dualMinSigners = uint8(bound(c.dualMinSigners, 0, 4));
        c.singleMinWeight = uint32(bound(c.singleMinWeight, 0, 50));
        c.dualMinWeight = uint32(bound(c.dualMinWeight, 0, 50));
        c.maxIntentTtlSeconds = uint64(bound(c.maxIntentTtlSeconds, 0, 100_000));

        vm.prank(treasury);
        reg.syncSignerWeights(_one(signers[0], 1)); // enabling is allowed (>= 1 signer)
        uint256 e = _epoch(treasury);
        bool valid = c.singleMinSigners >= 1 && c.dualMinSigners >= 2 && c.singleMinWeight > 0
            && c.dualMinWeight >= c.singleMinWeight && c.maxIntentTtlSeconds >= 60 && c.maxIntentTtlSeconds <= 86_400;

        if (!valid) vm.expectRevert(R.InvalidPolicyConfig.selector);
        vm.prank(treasury);
        reg.configurePolicy(c);

        R.TransferPolicy memory p = _policy(treasury);
        if (valid) {
            assertEq(p.policyEpoch, e + 1);
            assertEq(p.enabled, c.enabled);
            assertEq(p.allowSoloSingleSigner, c.allowSoloSingleSigner);
            assertEq(p.nonUsdRequiresDualApproval, c.nonUsdRequiresDualApproval);
            assertEq(p.singleMinSigners, c.singleMinSigners);
            assertEq(p.dualMinSigners, c.dualMinSigners);
            assertEq(p.singleMinWeight, c.singleMinWeight);
            assertEq(p.dualMinWeight, c.dualMinWeight);
            assertEq(p.maxIntentTtlSeconds, c.maxIntentTtlSeconds);
            assertEq(p.dualApprovalThresholdUsdCents, c.dualApprovalThresholdUsdCents);
            assertEq(p.activeSignerCount, 1);
        } else {
            assertEq(p.policyEpoch, e, "invalid config must not bump epoch");
            assertFalse(p.enabled);
            assertEq(p.singleMinWeight, 0, "invalid config must not partially apply");
        }
    }

    function testFuzz_SignerCountTracksNonzeroWeights(uint8 nAdd, uint8 nRemove, uint32 w) public {
        uint256 n = bound(nAdd, 1, 60);
        uint256 r = bound(nRemove, 0, n);
        w = uint32(bound(w, 1, type(uint32).max));
        vm.startPrank(treasury);
        reg.syncSignerWeights(_bulk(n, w));
        assertEq(_policy(treasury).activeSignerCount, n);
        reg.setRouteCommitment(ROUTE, true);
        reg.configurePolicy(_cfg());
        R.SignerWeightUpdate[] memory rm = _bulk(r, 0);
        reg.syncSignerWeights(rm);
        vm.stopPrank();
        assertEq(_policy(treasury).activeSignerCount, n - r);
        // transfers are auto-disabled exactly when the last signer is removed
        assertEq(_policy(treasury).enabled, n - r > 0);
        for (uint256 j; j < n; ++j) {
            // forge-lint: disable-next-line(unsafe-typecast)
            assertEq(reg.signerWeights(treasury, address(uint160(0x20000 + j))), j < r ? 0 : w);
        }
    }

    function testFuzz_TtlBoundary(uint64 ttl, uint64 offset) public {
        ttl = uint64(bound(ttl, 60, 86_400));
        offset = uint64(bound(offset, 0, 200_000));
        R.PolicyConfigInput memory c = _cfg();
        c.maxIntentTtlSeconds = ttl;
        _setup(2, 1, c);
        R.TransferIntent memory i = _intent(1);
        i.deadline = uint64(block.timestamp + offset);
        R.SignerApproval[] memory a = _approvals(i, 1);
        if (offset > ttl) vm.expectRevert(R.IntentTtlExceeded.selector);
        reg.verifyTransferAuthorization(i, a);
    }

    function testFuzz_DeadlineExpiry(uint64 elapsed) public {
        elapsed = uint64(bound(elapsed, 0, 1200));
        _setup(2);
        R.TransferIntent memory i = _intent(1); // deadline = now + 600
        R.SignerApproval[] memory a = _approvals(i, 1);
        skip(elapsed);
        if (elapsed > 600) vm.expectRevert(R.IntentExpired.selector);
        reg.verifyTransferAuthorization(i, a);
    }

    function testFuzz_ApprovalOrderingMustBeStrictlyAscending(uint8 x, uint8 y) public {
        uint256 ix = bound(x, 0, 7);
        uint256 iy = bound(y, 0, 7);
        _setup(8);
        R.TransferIntent memory i = _intent(1);
        bytes32 d = _transferDigest(i);
        R.SignerApproval[] memory a = new R.SignerApproval[](2);
        a[0] = R.SignerApproval(signers[ix], _sign(pks[ix], d));
        a[1] = R.SignerApproval(signers[iy], _sign(pks[iy], d));
        if (ix >= iy) vm.expectRevert(R.DuplicateOrUnsortedSigners.selector);
        reg.verifyTransferAuthorization(i, a);
    }

    function testFuzz_SyncOrderingMustBeStrictlyAscending(uint8 x, uint8 y) public {
        uint256 ix = bound(x, 0, 7);
        uint256 iy = bound(y, 0, 7);
        R.SignerWeightUpdate[] memory u = new R.SignerWeightUpdate[](2);
        u[0] = R.SignerWeightUpdate(signers[ix], 1);
        u[1] = R.SignerWeightUpdate(signers[iy], 1);
        if (ix >= iy) vm.expectRevert(R.DuplicateOrUnsortedSigners.selector);
        vm.prank(treasury);
        reg.syncSignerWeights(u);
        assertEq(_policy(treasury).activeSignerCount, ix >= iy ? 0 : 2);
    }

    function testFuzz_AnyByteFlippedInSignatureIsRejected(uint8 idx, uint8 mask) public {
        uint256 pos = bound(idx, 0, 64);
        mask = uint8(bound(mask, 1, 255));
        _setup(1);
        R.TransferIntent memory i = _intent(1);
        bytes memory sig = _sign(pks[0], _transferDigest(i));
        sig[pos] = bytes1(uint8(sig[pos]) ^ mask);
        R.SignerApproval[] memory a = new R.SignerApproval[](1);
        a[0] = R.SignerApproval(signers[0], sig);
        vm.expectRevert(R.InvalidSignature.selector);
        reg.verifyTransferAuthorization(i, a);
    }

    function testFuzz_TransferDigestMatchesIndependentComputation(R.TransferIntent memory i) public view {
        assertEq(reg.transferIntentDigest(i), _transferDigest(i));
    }

    function testFuzz_AdminDigestMatchesIndependentComputation(
        address t,
        uint8 action,
        bytes32 paramsHash,
        uint256 epoch,
        bytes32 nonce,
        uint64 deadline
    ) public view {
        R.PolicyAdminAuthorization memory a;
        a.treasuryAccount = t;
        a.action = R.AdminAction(bound(action, 0, 5));
        a.paramsHash = paramsHash;
        a.policyEpoch = epoch;
        a.nonce = nonce;
        a.deadline = deadline;
        bytes32 sh = keccak256(abi.encode(ADMIN_TYPEHASH, t, uint8(a.action), paramsHash, epoch, nonce, deadline));
        assertEq(reg.policyAdminAuthorizationDigest(a), keccak256(abi.encodePacked("\x19\x01", _domainSeparator(), sh)));
    }
}

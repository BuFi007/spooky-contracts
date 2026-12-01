// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TreasuryTransferPolicyRegistry as R} from "../src/bufi/transfer-policy/TreasuryTransferPolicyRegistry.sol";
import {RegistryTestBase} from "./TreasuryTransferPolicyRegistry.Base.t.sol";

/// @dev Acts as ONE treasury (msg.sender == handler) and drives random admin + consume sequences.
contract RegistryHandler is Test {
    R public reg;
    bytes32 public constant ROUTE = keccak256("handler-route");
    bytes32 public constant PAYLOAD = keccak256("handler-payload");

    address[] internal pool;
    uint256[] internal poolPk;
    bytes32[] public consumed;
    uint256 public ghostEpoch; // number of SUCCESSFUL admin mutations
    bool public replaySucceeded; // set if an already-consumed intent was ever accepted again
    uint256 public consumeSuccesses;

    constructor(R r) {
        reg = r;
        for (uint256 i; i < 6; ++i) {
            (address a, uint256 k) = makeAddrAndKey(string.concat("pool", vm.toString(i)));
            pool.push(a);
            poolPk.push(k);
        }
        for (uint256 i; i < 6; ++i) {
            for (uint256 j; j + 1 < 6 - i; ++j) {
                if (pool[j] > pool[j + 1]) {
                    (pool[j], pool[j + 1]) = (pool[j + 1], pool[j]);
                    (poolPk[j], poolPk[j + 1]) = (poolPk[j + 1], poolPk[j]);
                }
            }
        }
    }

    function poolAddr(uint256 i) external view returns (address) {
        return pool[i];
    }

    function consumedLength() external view returns (uint256) {
        return consumed.length;
    }

    // ---------------------------------------------------------------- admin actions

    function syncSigner(uint256 idx, uint32 w) external {
        idx = bound(idx, 0, 5);
        w = uint32(bound(w, 0, 5));
        R.SignerWeightUpdate[] memory u = new R.SignerWeightUpdate[](1);
        u[0] = R.SignerWeightUpdate(pool[idx], w);
        try reg.syncSignerWeights(u) {
            ++ghostEpoch;
        } catch {}
    }

    function syncPair(uint256 a, uint256 b, uint32 wa, uint32 wb) external {
        a = bound(a, 0, 5);
        b = bound(b, 0, 5);
        R.SignerWeightUpdate[] memory u = new R.SignerWeightUpdate[](2);
        u[0] = R.SignerWeightUpdate(pool[a], uint32(bound(wa, 0, 5)));
        u[1] = R.SignerWeightUpdate(pool[b], uint32(bound(wb, 0, 5)));
        try reg.syncSignerWeights(u) {
            ++ghostEpoch;
        } catch {}
    }

    function setRoute(bool allowed) external {
        try reg.setRouteCommitment(ROUTE, allowed) {
            ++ghostEpoch;
        } catch {}
    }

    function configure(uint256 seed) external {
        R.PolicyConfigInput memory c;
        c.enabled = seed & 1 == 1;
        c.allowSoloSingleSigner = (seed >> 1) & 1 == 1;
        c.nonUsdRequiresDualApproval = (seed >> 2) & 1 == 1;
        c.singleMinSigners = uint8(1 + ((seed >> 3) % 2));
        c.dualMinSigners = uint8(2 + ((seed >> 5) % 2));
        c.singleMinWeight = uint32(1 + ((seed >> 7) % 3));
        c.dualMinWeight = c.singleMinWeight + uint32((seed >> 9) % 4);
        c.maxIntentTtlSeconds = uint64(60 + ((seed >> 11) % 600));
        c.dualApprovalThresholdUsdCents = ((seed >> 20) % 3) * 1_000_000;
        try reg.configurePolicy(c) {
            ++ghostEpoch;
        } catch {}
    }

    function setEnabled(bool e) external {
        try reg.setEnabled(e) {
            ++ghostEpoch;
        } catch {}
    }

    function pause() external {
        try reg.pauseTransfers() {
            ++ghostEpoch;
        } catch {}
    }

    function bump() external {
        try reg.bumpPolicyEpoch() {
            ++ghostEpoch;
        } catch {}
    }

    // ---------------------------------------------------------------- consume

    function consume(uint256 amountSeed, uint256 nonce, uint256 mask, bool nonUsd) external {
        R.TransferIntent memory i;
        i.treasuryAccount = address(this);
        i.routeCommitment = ROUTE;
        i.payloadCommitment = PAYLOAD;
        i.amountUsdCents = (amountSeed % 3) * 1_000_000;
        i.isNonUsd = nonUsd;
        (,,,,,,,,,, uint256 epoch) = reg.policies(address(this));
        i.policyEpoch = epoch;
        i.intentNonce = bytes32(nonce % 3); // small space => frequent replay attempts
        i.deadline = uint64(block.timestamp + 60);
        bytes32 h = reg.transferIntentDigest(i);
        bool already = reg.consumedIntents(h);

        uint256 count;
        for (uint256 k; k < 6; ++k) {
            if ((mask >> k) & 1 == 1) ++count;
        }
        R.SignerApproval[] memory a = new R.SignerApproval[](count);
        uint256 at;
        for (uint256 k; k < 6; ++k) {
            if ((mask >> k) & 1 == 1) {
                (uint8 v, bytes32 r, bytes32 s) = vm.sign(poolPk[k], h);
                a[at++] = R.SignerApproval(pool[k], abi.encodePacked(r, s, v));
            }
        }
        try reg.consumeTransferAuthorization(i, a) returns (bytes32 rh, uint32, uint8, bool) {
            if (already) replaySucceeded = true;
            if (rh != h) replaySucceeded = true; // digest must be what we computed
            consumed.push(rh);
            ++consumeSuccesses;
        } catch {}
    }
}

contract TreasuryTransferPolicyRegistryInvariantTest is RegistryTestBase {
    RegistryHandler internal handler;

    function setUp() public override {
        super.setUp();
        handler = new RegistryHandler(reg);
        targetContract(address(handler));
        bytes4[] memory sel = new bytes4[](8);
        sel[0] = handler.syncSigner.selector;
        sel[1] = handler.syncPair.selector;
        sel[2] = handler.setRoute.selector;
        sel[3] = handler.configure.selector;
        sel[4] = handler.setEnabled.selector;
        sel[5] = handler.pause.selector;
        sel[6] = handler.bump.selector;
        sel[7] = handler.consume.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: sel}));
    }

    /// Guards against a vacuous invariant run: the handler's happy path really consumes, and replays are refused.
    function test_HandlerHappyPathConsumesAndReplayIsRefused() public {
        handler.syncSigner(0, 1);
        handler.setRoute(true);
        handler.configure(1 | (uint256(1) << 7) | (uint256(1) << 20)); // enabled, weights 1, threshold 1_000_000
        handler.consume(0, 0, 1, false);
        assertEq(handler.consumeSuccesses(), 1);
        assertEq(handler.consumedLength(), 1);
        handler.consume(0, 0, 1, false); // identical intent: must be refused
        assertEq(handler.consumeSuccesses(), 1);
        assertFalse(handler.replaySucceeded());
        assertTrue(reg.consumedIntents(handler.consumed(0)));
    }

    /// consumedIntents is never unset, and an already-consumed intent is never accepted again.
    function invariant_ConsumedIntentsNeverUnsetAndNeverReplayable() public view {
        uint256 len = handler.consumedLength();
        for (uint256 k; k < len; ++k) {
            assertTrue(reg.consumedIntents(handler.consumed(k)), "consumed intent was unset");
        }
        assertFalse(handler.replaySucceeded(), "a consumed intent was accepted twice");
    }

    /// activeSignerCount always equals the number of signers with a nonzero weight.
    function invariant_ActiveSignerCountEqualsNonzeroWeights() public view {
        uint256 nonzero;
        for (uint256 k; k < 6; ++k) {
            if (reg.signerWeights(address(handler), handler.poolAddr(k)) > 0) ++nonzero;
        }
        assertEq(_policy(address(handler)).activeSignerCount, nonzero);
    }

    /// policyEpoch increases by exactly one per successful admin mutation (and never otherwise).
    function invariant_EpochCountsSuccessfulMutations() public view {
        assertEq(_policy(address(handler)).policyEpoch, handler.ghostEpoch());
    }

    /// An enabled policy always has at least one signer and an initialised quorum.
    function invariant_EnabledImpliesSignersAndInitialisedPolicy() public view {
        R.TransferPolicy memory p = _policy(address(handler));
        if (p.enabled) {
            assertGt(p.activeSignerCount, 0);
            assertGt(p.singleMinWeight, 0);
        }
        assertLe(p.activeSignerCount, 255);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

/// @dev Configurable ERC-1271 smart account / signer used only by tests.
/// Normal mode validates an ECDSA signature produced by `owner` over the supplied hash.
contract MockERC1271Signer {
    enum Mode {
        Valid,
        WrongMagic,
        LongReturn,
        ShortReturn,
        DirtyPadding,
        Revert,
        ReturnBomb,
        RevertBomb,
        BurnGas
    }

    address public owner;
    Mode public mode;

    constructor(address owner_) {
        owner = owner_;
    }

    function setMode(Mode newMode) external {
        mode = newMode;
    }

    function isValidSignature(bytes32 hash, bytes calldata signature) external view returns (bytes4) {
        Mode m = mode;
        if (m == Mode.Revert) revert("mock revert");
        if (m == Mode.WrongMagic) return 0xffffffff;
        if (m == Mode.ShortReturn) {
            assembly {
                mstore(0x00, shl(224, 0x1626ba7e))
                return(0x00, 4)
            }
        }
        if (m == Mode.LongReturn) {
            assembly {
                mstore(0x00, shl(224, 0x1626ba7e))
                return(0x00, 64)
            }
        }
        if (m == Mode.DirtyPadding) {
            assembly {
                mstore(0x00, or(shl(224, 0x1626ba7e), 1))
                return(0x00, 32)
            }
        }
        if (m == Mode.ReturnBomb) {
            assembly {
                return(0x00, 200000)
            }
        }
        if (m == Mode.RevertBomb) {
            assembly {
                revert(0x00, 200000)
            }
        }
        if (m == Mode.BurnGas) {
            assembly {
                invalid()
            }
        }
        (address recovered, ECDSA.RecoverError err,) = ECDSA.tryRecover(hash, signature);
        if (err == ECDSA.RecoverError.NoError && recovered == owner) return 0x1626ba7e;
        return 0xffffffff;
    }
}

/// @dev ERC-1271 signer that tries to re-enter the registry (inside the registry's staticcall)
/// and reports a valid magic ONLY if the re-entrant call failed.
contract MockReentrantSigner {
    address public registry;
    bytes public attackData;

    function configure(address registry_, bytes calldata attackData_) external {
        registry = registry_;
        attackData = attackData_;
    }

    function isValidSignature(bytes32, bytes calldata) external returns (bytes4) {
        (bool ok,) = registry.call(attackData);
        if (ok) return 0xffffffff;
        return 0x1626ba7e;
    }
}

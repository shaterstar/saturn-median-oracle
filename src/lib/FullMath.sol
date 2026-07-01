// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * @title  FullMath
 * @notice 512-bit multiply-then-divide: computes floor(a*b/denominator) with
 *         full precision, so the intermediate a*b may exceed 2^256 without
 *         overflowing. Standard Remco Bloemen / OpenZeppelin implementation.
 *
 *         Needed by the TWAP oracle: a UQ112x112 cumulative price (up to ~2^224)
 *         multiplied by a WAD/decimals scale would overflow a plain uint256.
 */
library FullMath {
    function mulDiv(uint256 a, uint256 b, uint256 denominator) internal pure returns (uint256 result) {
        unchecked {
            // 512-bit product [prod1 prod0] = a * b
            uint256 prod0;
            uint256 prod1;
            assembly {
                let mm := mulmod(a, b, not(0))
                prod0 := mul(a, b)
                prod1 := sub(sub(mm, prod0), lt(mm, prod0))
            }

            // Fast path: no overflow into the high bits
            if (prod1 == 0) {
                require(denominator > 0, "FullMath: div by zero");
                assembly {
                    result := div(prod0, denominator)
                }
                return result;
            }

            // Make sure the result fits in 256 bits
            require(denominator > prod1, "FullMath: overflow");

            // Subtract 256-bit remainder from 512-bit number
            uint256 remainder;
            assembly {
                remainder := mulmod(a, b, denominator)
                prod1 := sub(prod1, gt(remainder, prod0))
                prod0 := sub(prod0, remainder)
            }

            // Factor powers of two out of the denominator
            uint256 twos = denominator & (~denominator + 1);
            assembly {
                denominator := div(denominator, twos)
                prod0 := div(prod0, twos)
                twos := add(div(sub(0, twos), twos), 1)
            }
            prod0 |= prod1 * twos;

            // Invert denominator mod 2^256 via Newton-Raphson
            uint256 inverse = (3 * denominator) ^ 2;
            inverse *= 2 - denominator * inverse;
            inverse *= 2 - denominator * inverse;
            inverse *= 2 - denominator * inverse;
            inverse *= 2 - denominator * inverse;
            inverse *= 2 - denominator * inverse;
            inverse *= 2 - denominator * inverse;

            result = prod0 * inverse;
            return result;
        }
    }
}

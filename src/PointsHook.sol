// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BaseHook} from "v4-periphery/src/utils/BaseHook.sol";

import {Currency} from "v4-core/types/Currency.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId} from "v4-core/types/PoolId.sol";
import {BalanceDelta} from "v4-core/types/BalanceDelta.sol";
import {SwapParams} from "v4-core/types/PoolOperation.sol";

import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";

import {Hooks} from "v4-core/libraries/Hooks.sol";

contract PointsHook is BaseHook {
    mapping(address => mapping(bytes32 => uint256)) internal pointsBalance;

    event PointsAwarded(address indexed user, bytes32 indexed poolId, uint256 amount);
    event PointsSlashed(address indexed user, bytes32 indexed poolId, uint256 amount);

    constructor(IPoolManager _manager) BaseHook(_manager) {}

    // Set up hook permissions to return `true`
    // for the two hook functions we are using
    function getHookPermissions()
        public
        pure
        override
        returns (Hooks.Permissions memory)
    {
        return
            Hooks.Permissions({
                beforeInitialize: false,
                afterInitialize: false,
                beforeAddLiquidity: false,
                beforeRemoveLiquidity: false,
                afterAddLiquidity: false,
                afterRemoveLiquidity: false,
                beforeSwap: false,
                afterSwap: true,
                beforeDonate: false,
                afterDonate: false,
                beforeSwapReturnDelta: false,
                afterSwapReturnDelta: false,
                afterAddLiquidityReturnDelta: false,
                afterRemoveLiquidityReturnDelta: false
            });
    }

    function pointsOf(address user, PoolId poolId) external view returns (uint256) {
        return pointsBalance[user][PoolId.unwrap(poolId)];
    }

    function _assignPoints(
        PoolId poolId,
        bytes calldata hookData,
        uint256 points
    ) internal {
        // If no hookData is passed in, no points will be assigned to anyone
        if (points == 0 || hookData.length == 0) return;

        // Extract user address from hookData
        address user = abi.decode(hookData, (address));

        // If there is hookData but not in the format we're expecting and user address is zero
        // nobody gets any points
        if (user == address(0)) return;

        // Mint points to the user
        bytes32 poolKey = PoolId.unwrap(poolId);
        pointsBalance[user][poolKey] += points;
        emit PointsAwarded(user, poolKey, points);
    }

    function _burnPoints(
        PoolId poolId,
        bytes calldata hookData,
        uint256 points
    ) internal {
        // Skip when nothing to burn or we lack metadata to identify holder.
        if (points == 0 || hookData.length == 0) return;

        address user = abi.decode(hookData, (address));
        if (user == address(0)) return;

        bytes32 poolKey = PoolId.unwrap(poolId);
        uint256 currentPoints = pointsBalance[user][poolKey];
        if (currentPoints == 0) return;

        // Clamp burn to the user's current balance to avoid underflow.
        uint256 burnAmount = points > currentPoints ? currentPoints : points;
        if (burnAmount == 0) return;

        pointsBalance[user][poolKey] = currentPoints - burnAmount;
        emit PointsSlashed(user, poolKey, burnAmount);
    }

    function _afterSwap(
        address,
        PoolKey calldata key,
        SwapParams calldata swapParams,
        BalanceDelta delta,
        bytes calldata hookData
    ) internal override returns (bytes4, int128) {
        // If this is not an ETH-TOKEN pool with this hook attached, ignore
        if (!key.currency0.isAddressZero()) return (this.afterSwap.selector, 0);

        // Track ETH flow direction: negative => user paid ETH, positive => user received ETH.
        int128 amount0Delta = delta.amount0();

        // We only mint points if user is buying TOKEN with ETH
        if (swapParams.zeroForOne) {
            // Mint points equal to 20% of the amount of ETH they spent
            // Since it's a zeroForOne swap:
            // if amountSpecified < 0:
            //      this is an "exact input for output" swap
            //      amount of ETH they spent is equal to |amountSpecified|
            // if amountSpecified > 0:
            //      this is an "exact output for input" swap
            //      amount of ETH they spent is equal to BalanceDelta.amount0()

            // Positive amount0 means the pool paid ETH out, so user did not spend ETH.
            if (amount0Delta >= 0) return (this.afterSwap.selector, 0);

            uint256 ethSpendAmount = uint256(int256(-amount0Delta));
            uint256 pointsForSwap = ethSpendAmount / 5;

            // Mint the points
            // Bytes calldata HookData  - this can encode any arbitrary data
            // But hook data may not be passed in, it might be zero length

            _assignPoints(key.toId(), hookData, pointsForSwap);

            return (this.afterSwap.selector, 0);
        }

        // If user is selling TOKEN for ETH, burn points at the same rate
        // Non-positive amount0 means no ETH left the pool, so nothing should be burned.
        if (amount0Delta <= 0) return (this.afterSwap.selector, 0);

        uint256 ethReceiveAmount = uint256(int256(amount0Delta));
        uint256 pointsToBurn = ethReceiveAmount / 5;

        _burnPoints(key.toId(), hookData, pointsToBurn);

        return (this.afterSwap.selector, 0);
    }
}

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
    error TokenFeeOverflow();
    error InvalidPoolKey();

    uint256 internal constant BIPS_DENOMINATOR = 10_000;
    uint256 internal constant START_FEE_BIPS = 9_000; // 90%
    uint256 internal constant END_FEE_BIPS = 100; // 1%
    uint256 internal constant FEE_DECAY_DURATION = 2 hours;

    mapping(address => mapping(bytes32 => uint256)) internal pointsBalance;
    mapping(bytes32 => uint256) internal poolCreationTimestamp;
    mapping(bytes32 => uint256) internal pointsFeesCollected;
    mapping(bytes32 => uint256) internal tokenFeesCollected;

    event PointsAwarded(address indexed user, bytes32 indexed poolId, uint256 amount);
    event PointsSlashed(address indexed user, bytes32 indexed poolId, uint256 amount);
    event PointsFeeAccrued(bytes32 indexed poolId, uint256 amount, uint256 feeBips);
    event TokenFeeQueued(bytes32 indexed poolId, uint256 amount, uint256 feeBips);
    event TokenFeeBurned(bytes32 indexed poolId, uint256 amount);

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
                beforeInitialize: true,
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
                afterSwapReturnDelta: true,
                afterAddLiquidityReturnDelta: false,
                afterRemoveLiquidityReturnDelta: false
            });
    }

    function pointsOf(address user, PoolId poolId) external view returns (uint256) {
        return pointsBalance[user][PoolId.unwrap(poolId)];
    }

    function poolCreationTime(PoolId poolId) external view returns (uint256) {
        return poolCreationTimestamp[PoolId.unwrap(poolId)];
    }

    function pointsFeesForPool(PoolId poolId) external view returns (uint256) {
        return pointsFeesCollected[PoolId.unwrap(poolId)];
    }

    function tokenFeesForPool(PoolId poolId) external view returns (uint256) {
        return tokenFeesCollected[PoolId.unwrap(poolId)];
    }

    function burnTokenFees(PoolKey calldata key) external returns (uint256 burned) {
        if (address(key.hooks) != address(this)) revert InvalidPoolKey();

        bytes32 poolKey = PoolId.unwrap(key.toId());
        burned = tokenFeesCollected[poolKey];
        if (burned == 0) return 0;

        tokenFeesCollected[poolKey] = 0;
        poolManager.take(key.currency1, address(this), burned);
        key.currency1.transfer(address(0), burned);

        emit TokenFeeBurned(poolKey, burned);
    }

    function _beforeInitialize(address, PoolKey calldata key, uint160)
        internal
        override
        returns (bytes4)
    {
        bytes32 poolKey = PoolId.unwrap(key.toId());

        // Only set on first initialization; subsequent calls leave the original timestamp intact.
        if (poolCreationTimestamp[poolKey] == 0) {
            poolCreationTimestamp[poolKey] = block.timestamp;
        }

        return this.beforeInitialize.selector;
    }

    function _currentFeeBips(bytes32 poolKey) internal view returns (uint256) {
        uint256 creation = poolCreationTimestamp[poolKey];

        if (creation == 0) return START_FEE_BIPS;
        if (START_FEE_BIPS <= END_FEE_BIPS) return END_FEE_BIPS;

        uint256 elapsed = block.timestamp - creation;
        if (elapsed >= FEE_DECAY_DURATION) return END_FEE_BIPS;

        uint256 feeRange = START_FEE_BIPS - END_FEE_BIPS;
        uint256 feeReduction = (feeRange * elapsed) / FEE_DECAY_DURATION;
        return START_FEE_BIPS - feeReduction;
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

        // Mint points to the user after applying the time-decaying fee schedule.
        bytes32 poolKey = PoolId.unwrap(poolId);
        uint256 feeBips = _currentFeeBips(poolKey);
        uint256 feeAmount = (points * feeBips) / BIPS_DENOMINATOR;
        uint256 netPoints = points - feeAmount;

        if (feeAmount > 0) {
            pointsFeesCollected[poolKey] += feeAmount;
            emit PointsFeeAccrued(poolKey, feeAmount, feeBips);
        }

        if (netPoints == 0) return;

        pointsBalance[user][poolKey] += netPoints;
        emit PointsAwarded(user, poolKey, netPoints);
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
        PoolId poolId = key.toId();
        bytes32 poolKey = PoolId.unwrap(poolId);
        int128 hookReturnDelta;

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

            // Casting is safe because amount0Delta < 0 here, so -amount0Delta fits within int128 bounds.
            // forge-lint: disable-next-line(unsafe-typecast)
            uint256 ethSpendAmount = uint256(int256(-amount0Delta));
            uint256 pointsForSwap = ethSpendAmount / 5;

            // Apply time-decaying fee to the TOKEN output and retain it in the hook.
            int128 amount1Delta = delta.amount1();
            if (amount1Delta > 0) {
                // Casting is safe because amount1Delta > 0 and <= type(int128).max.
                // forge-lint: disable-next-line(unsafe-typecast)
                uint256 tokenOut = uint256(int256(amount1Delta));
                uint256 feeBips = _currentFeeBips(poolKey);
                uint256 tokenFee = (tokenOut * feeBips) / BIPS_DENOMINATOR;

                if (tokenFee > 0) {
                    if (tokenFee > uint256(int256(type(int128).max))) revert TokenFeeOverflow();
                    tokenFeesCollected[poolKey] += tokenFee;
                    emit TokenFeeQueued(poolKey, tokenFee, feeBips);
                    // Casting is safe because tokenFee is bounded to int128 max just above.
                    // forge-lint: disable-next-line(unsafe-typecast)
                    hookReturnDelta = int128(int256(tokenFee));
                }
            }

            // Mint the points
            // Bytes calldata HookData  - this can encode any arbitrary data
            // But hook data may not be passed in, it might be zero length

            _assignPoints(poolId, hookData, pointsForSwap);

            return (this.afterSwap.selector, hookReturnDelta);
        }

        // If user is selling TOKEN for ETH, burn points at the same rate
        // Non-positive amount0 means no ETH left the pool, so nothing should be burned.
        if (amount0Delta <= 0) return (this.afterSwap.selector, 0);

        // Casting is safe because amount0Delta > 0 in this branch, so the value fits within int128.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 ethReceiveAmount = uint256(int256(amount0Delta));
        uint256 pointsToBurn = ethReceiveAmount / 5;

        _burnPoints(poolId, hookData, pointsToBurn);

        return (this.afterSwap.selector, 0);
    }
}

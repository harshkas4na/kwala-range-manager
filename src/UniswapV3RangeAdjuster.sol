// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.0;
pragma abicoder v2;

import "../lib/openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import "../lib/v3-core/contracts/interfaces/IUniswapV3Factory.sol";
import "../lib/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import "../lib/v3-periphery/contracts/interfaces/INonfungiblePositionManager.sol";

// SwapRouter interface - simplified version with only what we need
interface ISwapRouter {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }
    
    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
}

contract UniswapV3RangeAdjuster {
    // Added enum for tracking adjustment states
    enum AdjustmentState { NONE, LIQUIDITY_REMOVED, TOKENS_BALANCED, COMPLETED }
    
    // Events
    event PositionRegistered(
        address indexed pool,
        uint256 indexed tokenId,
        address owner,
        int24 tickLower,
        int24 tickUpper,
        int24 tickSpacing
    );
    
    event RangeAdjusted(
        address indexed pool,
        uint256 indexed oldTokenId,
        uint256 indexed newTokenId,
        int24 oldLower,
        int24 oldUpper,
        int24 newLower,
        int24 newUpper
    );
    
    event PositionUnregistered(
        address indexed pool,
        uint256 indexed tokenId
    );
    
    event PositionUnregisteredWithTopic(
        address indexed pool,
        uint256 indexed tokenId
    );
    
    event AdjustmentFailed(
        uint256 indexed tokenId,
        string reason
    );
    
    event AdjustmentStepOneComplete(
        address indexed pool,
        uint256 indexed tokenId,
        int24 newLowerTick,
        int24 newUpperTick,
        address token0,
        address token1,
        uint24 fee
    );
    
    // New event for step two completion
    event TokensBalancedComplete(
        address indexed pool,
        uint256 indexed tokenId,
        uint256 amount0,
        uint256 amount1
    );
    
    // Event for automation admin changes
    event AutomationAdminUpdated(
        address indexed previousAdmin,
        address indexed newAdmin
    );
    
    // Constants
    int24 private constant FIXED_LOWER_TICK = -6000;
    int24 private constant FIXED_UPPER_TICK = 6000;
    
    // Enhanced adjustment tracking with state
    struct AdjustmentData {
        address pool;
        int24 newLowerTick;
        int24 newUpperTick;
        address token0;
        address token1;
        uint24 fee;
        AdjustmentState state;
        uint256 amount0;
        uint256 amount1;
        uint256 timestamp;
    }
    
    // State variables
    address public owner;
    address public automationAdmin;
    
    INonfungiblePositionManager public immutable positionManager;
    IUniswapV3Factory public immutable factory;
    ISwapRouter public immutable swapRouter;
    
    mapping(uint256 => address) public positionOwners;
    mapping(uint256 => bool) public activePositions;
    mapping(uint256 => uint256) public positionReplacements;
    mapping(uint256 => AdjustmentData) public pendingAdjustments;
    
    // New timeout for emergency withdrawals (24 hours)
    uint256 public constant ADJUSTMENT_TIMEOUT = 24 hours;
    
    // Modifiers
    modifier onlyOwner() {
        require(msg.sender == owner, "Only owner can call this function");
        _;
    }
    
    modifier onlyAutomationAdmin() {
        require(msg.sender == automationAdmin, "Only automation admin can call this function");
        _;
    }
    
    constructor(
        address _positionManager,
        address _swapRouter
    ) {
        owner = msg.sender;
        positionManager = INonfungiblePositionManager(_positionManager);
        factory = IUniswapV3Factory(0x0227628f3F023bb0B980b67D528571c95c6DaC1c); // Sepolia factory
        swapRouter = ISwapRouter(_swapRouter);
    }
    
    // Set automation admin address
    function setAutomationAdmin(address _newAdmin) external onlyOwner {
        require(_newAdmin != address(0), "Invalid admin address");
        address previousAdmin = automationAdmin;
        automationAdmin = _newAdmin;
        emit AutomationAdminUpdated(previousAdmin, _newAdmin);
    }
    
    // Registration function remains the same
    function registerPosition(uint256 tokenId) external {
        // Get position details from Uniswap
        (, , address token0, address token1, uint24 fee, int24 tickLower, int24 tickUpper, uint128 liquidity, , , , ) = 
            positionManager.positions(tokenId);
        
        require(liquidity > 0, "Position must have liquidity");
        
        address pool = factory.getPool(token0, token1, fee);
        require(pool != address(0), "Pool does not exist");
        
        int24 tickSpacing = IUniswapV3Pool(pool).tickSpacing();
        
        positionOwners[tokenId] = msg.sender;
        activePositions[tokenId] = true;
        
        emit PositionRegistered(
            pool,
            tokenId,
            msg.sender,
            tickLower,
            tickUpper,
            tickSpacing
        );
    }
    
    // Unregistration function remains the same
    function unregisterPosition(uint256 tokenId) external {
        require(positionOwners[tokenId] == msg.sender || msg.sender == address(this), "Not position owner or self");
        require(activePositions[tokenId], "Position not active");
        
        (, , address token0, address token1, uint24 fee, , , , , , , ) = 
            positionManager.positions(tokenId);
        
        address pool = factory.getPool(token0, token1, fee);
        
        activePositions[tokenId] = false;
        
        // Clear any pending adjustments
        if (pendingAdjustments[tokenId].state != AdjustmentState.NONE) {
            delete pendingAdjustments[tokenId];
        }
        
        emit PositionUnregistered(pool, tokenId);
        emit PositionUnregisteredWithTopic(pool, tokenId);
    }
    
    // STEP 1: Begin position adjustment by collecting fees and decreasing liquidity
    function startPositionAdjustment(
        address /*_sender*/,
        address pool,
        uint256 tokenId,
        int24 newLowerTick,
        int24 newUpperTick
    ) external onlyAutomationAdmin {
        require(activePositions[tokenId], "Position not active");
        
        (, , address token0, address token1, uint24 fee, int24 oldLowerTick, int24 oldUpperTick, uint128 liquidity, , , , ) = 
            positionManager.positions(tokenId);
        
        if (liquidity == 0) return;
        
        // Get tick spacing for alignment
        int24 tickSpacing;
        try IUniswapV3Pool(pool).tickSpacing() returns (int24 spacing) {
            tickSpacing = spacing;
        } catch {
            if (fee == 500) tickSpacing = 10;
            else if (fee == 3000) tickSpacing = 60;
            else if (fee == 10000) tickSpacing = 200;
            else tickSpacing = 60;
        }
        
        (int24 alignedLowerTick, int24 alignedUpperTick) = getAlignedTicks(
            tickSpacing,
            newLowerTick,
            newUpperTick
        );
        
        // Initialize adjustment data with state
        pendingAdjustments[tokenId] = AdjustmentData({
            pool: pool,
            newLowerTick: alignedLowerTick,
            newUpperTick: alignedUpperTick,
            token0: token0,
            token1: token1,
            fee: fee,
            state: AdjustmentState.NONE,
            amount0: 0,
            amount1: 0,
            timestamp: block.timestamp
        });
        
        bool success = false;
        string memory errorMsg = "";
        
        // Execute step one
        try this.executeStepOneOperations(tokenId) returns (bool result) {
            success = result;
        } catch Error(string memory reason) {
            errorMsg = reason;
            success = false;
        } catch {
            errorMsg = "Unknown error in step one";
            success = false;
        }
        
        if (success) {
            // Update state to indicate liquidity has been removed
            pendingAdjustments[tokenId].state = AdjustmentState.LIQUIDITY_REMOVED;
            
            emit AdjustmentStepOneComplete(
                pool,
                tokenId,
                alignedLowerTick,
                alignedUpperTick,
                token0,
                token1,
                fee
            );
        } else {
            delete pendingAdjustments[tokenId];
            emit AdjustmentFailed(tokenId, errorMsg);
        }
    }
    
    // STEP 2: Balance tokens for the new position
    function balanceTokensForAdjustment(
        address /*_sender*/,
        uint256 tokenId
    ) external onlyAutomationAdmin {
        require(activePositions[tokenId], "Position not active");
        
        AdjustmentData storage adjustmentData = pendingAdjustments[tokenId];
        require(adjustmentData.state == AdjustmentState.LIQUIDITY_REMOVED, "Liquidity not removed yet");
        
        // Get current token balances
        uint256 amount0 = IERC20(adjustmentData.token0).balanceOf(address(this));
        uint256 amount1 = IERC20(adjustmentData.token1).balanceOf(address(this));
        
        if (amount0 == 0 && amount1 == 0) {
            delete pendingAdjustments[tokenId];
            emit AdjustmentFailed(tokenId, "No tokens available for balancing");
            return;
        }
        
        bool success = false;
        string memory errorMsg = "";
        
        // Balance tokens
        try this.executeStepTwoOperations(
            adjustmentData.pool,
            adjustmentData.token0,
            adjustmentData.token1,
            adjustmentData.fee,
            adjustmentData.newLowerTick,
            adjustmentData.newUpperTick
        ) returns (uint256 _amount0, uint256 _amount1) {
            // Update token amounts in state
            adjustmentData.amount0 = _amount0;
            adjustmentData.amount1 = _amount1;
            success = true;
        } catch Error(string memory reason) {
            errorMsg = reason;
            success = false;
        } catch {
            errorMsg = "Unknown error in step two";
            success = false;
        }
        
        if (success) {
            // Update state to indicate tokens are balanced
            adjustmentData.state = AdjustmentState.TOKENS_BALANCED;
            adjustmentData.timestamp = block.timestamp;
            
            emit TokensBalancedComplete(
                adjustmentData.pool,
                tokenId,
                adjustmentData.amount0,
                adjustmentData.amount1
            );
        } else {
            emit AdjustmentFailed(tokenId, errorMsg);
        }
    }
    
    // STEP 3: Complete position adjustment by minting a new position
    function completePositionAdjustment(
        address /*_sender*/,
        uint256 tokenId
    ) external onlyAutomationAdmin {
        require(activePositions[tokenId], "Position not active");
        
        AdjustmentData memory adjustmentData = pendingAdjustments[tokenId];
        require(adjustmentData.state == AdjustmentState.TOKENS_BALANCED, "Tokens not balanced yet");
        
        address positionOwner = positionOwners[tokenId];
        
        (, , , , , int24 oldLowerTick, int24 oldUpperTick, , , , , ) = 
            positionManager.positions(tokenId);
        
        // Get the stored token amounts
        uint256 amount0 = adjustmentData.amount0;
        uint256 amount1 = adjustmentData.amount1;
        
        if (amount0 == 0 && amount1 == 0) {
            delete pendingAdjustments[tokenId];
            emit AdjustmentFailed(tokenId, "No tokens available for new position");
            return;
        }
        
        bool success = false;
        string memory errorMsg = "";
        uint256 newTokenId = 0;
        
        // Approve tokens for Position Manager to use
        try IERC20(adjustmentData.token0).approve(address(positionManager), amount0) {} catch {
            delete pendingAdjustments[tokenId];
            emit AdjustmentFailed(tokenId, "Token0 approval failed");
            return;
        }
        
        try IERC20(adjustmentData.token1).approve(address(positionManager), amount1) {} catch {
            delete pendingAdjustments[tokenId];
            emit AdjustmentFailed(tokenId, "Token1 approval failed");
            return;
        }
        
        // Mint new position
        try this.mintPosition(
            adjustmentData.token0,
            adjustmentData.token1,
            adjustmentData.fee,
            adjustmentData.newLowerTick,
            adjustmentData.newUpperTick,
            amount0,
            amount1,
            address(this)
        ) returns (uint256 _newTokenId) {
            newTokenId = _newTokenId;
            success = true;
        } catch Error(string memory reason) {
            errorMsg = reason;
            success = false;
        } catch {
            errorMsg = "Unknown error in step three";
            success = false;
        }
        
        // Clean up adjustment data regardless of outcome
        delete pendingAdjustments[tokenId];
        
        if (success) {
            // Transfer new position to original owner
            try positionManager.safeTransferFrom(address(this), positionOwner, newTokenId) {
                // Register the new position
                positionOwners[newTokenId] = positionOwner;
                activePositions[newTokenId] = true;
                
                // Record the replacement relationship
                positionReplacements[tokenId] = newTokenId;
                
                // Emit events
                (,,,,,int24 newTickLower, int24 newTickUpper,,,,,) = positionManager.positions(newTokenId);
                int24 tickSpacing = IUniswapV3Pool(adjustmentData.pool).tickSpacing();
                
                emit PositionRegistered(
                    adjustmentData.pool,
                    newTokenId,
                    positionOwner,
                    newTickLower,
                    newTickUpper,
                    tickSpacing
                );
                
                emit RangeAdjusted(
                    adjustmentData.pool,
                    tokenId,
                    newTokenId,
                    oldLowerTick, 
                    oldUpperTick,
                    newTickLower,
                    newTickUpper
                );  
                
                // Mark the old position as inactive
                activePositions[tokenId] = false;
                emit PositionUnregistered(adjustmentData.pool, tokenId);
                emit PositionUnregisteredWithTopic(adjustmentData.pool, tokenId);
            } catch {
                emit AdjustmentFailed(tokenId, "Failed to transfer new position to owner");
            }
        } else {
            emit AdjustmentFailed(tokenId, errorMsg);
        }
    }
    
    // Execute step one operations (decrease liquidity and collect fees)
    function executeStepOneOperations(uint256 tokenId) external returns (bool) {
        // 1. Decrease all liquidity from the position
        (, , , , , , , uint128 liquidity, , , , ) = positionManager.positions(tokenId);
        
        if (liquidity > 0) {
            INonfungiblePositionManager.DecreaseLiquidityParams memory params = 
                INonfungiblePositionManager.DecreaseLiquidityParams({
                    tokenId: tokenId,
                    liquidity: liquidity,
                    amount0Min: 0,
                    amount1Min: 0,
                    deadline: block.timestamp + 300
                });
            
            try positionManager.decreaseLiquidity(params) {
                // 2. Collect all fees
                INonfungiblePositionManager.CollectParams memory collectParams = 
                    INonfungiblePositionManager.CollectParams({
                        tokenId: tokenId,
                        recipient: address(this),
                        amount0Max: type(uint128).max,
                        amount1Max: type(uint128).max
                    });
                
                try positionManager.collect(collectParams) returns (uint256, uint256) {
                    return true;
                } catch {
                    return false;
                }
            } catch {
                return false;
            }
        }
        
        return true;
    }
    
    // Execute step two operations (balance tokens)
    function executeStepTwoOperations(
        address pool,
        address token0,
        address token1,
        uint24 fee,
        int24 tickLower,
        int24 tickUpper
    ) external returns (uint256 finalAmount0, uint256 finalAmount1) {
        // Get token balances
        uint256 amount0 = IERC20(token0).balanceOf(address(this));
        uint256 amount1 = IERC20(token1).balanceOf(address(this));
        
        // Always ensure minimum balance for both tokens
        // If one token has less than 10% of the other, balance them
        if (amount0 > 0 && amount1 > 0) {
            if (amount0 > amount1 * 10) {
                // Too much token0, swap some for token1
                uint256 amountToSwap = amount0 / 2;
                swapExactInputSingle(token0, token1, fee, amountToSwap);
            } else if (amount1 > amount0 * 10) {
                // Too much token1, swap some for token0
                uint256 amountToSwap = amount1 / 2;
                swapExactInputSingle(token1, token0, fee, amountToSwap);
            }
        } else if (amount0 > 0 && amount1 == 0) {
            // Only token0, swap half for token1
            uint256 amountToSwap = amount0 / 2;
            swapExactInputSingle(token0, token1, fee, amountToSwap);
        } else if (amount1 > 0 && amount0 == 0) {
            // Only token1, swap half for token0
            uint256 amountToSwap = amount1 / 2;
            swapExactInputSingle(token1, token0, fee, amountToSwap);
        }
        
        // Return final balances after swaps
        finalAmount0 = IERC20(token0).balanceOf(address(this));
        finalAmount1 = IERC20(token1).balanceOf(address(this));
        
        return (finalAmount0, finalAmount1);
    }
    
    // Mint new position (for step three)
    function mintPosition(
        address token0,
        address token1,
        uint24 fee,
        int24 tickLower,
        int24 tickUpper,
        uint256 amount0Desired,
        uint256 amount1Desired,
        address recipient
    ) external returns (uint256 tokenId) {
        // Parameters for minting
        INonfungiblePositionManager.MintParams memory params = 
            INonfungiblePositionManager.MintParams({
                token0: token0,
                token1: token1,
                fee: fee,
                tickLower: tickLower,
                tickUpper: tickUpper,
                amount0Desired: amount0Desired,
                amount1Desired: amount1Desired,
                amount0Min: 0,
                amount1Min: 0,
                recipient: recipient,
                deadline: block.timestamp + 300
            });
        
        // Mint the position
        (tokenId, , , ) = positionManager.mint(params);
        
        return tokenId;
    }
    
    // Helper for token swaps
    function swapExactInputSingle(
        address tokenIn,
        address tokenOut,
        uint24 fee,
        uint256 amountIn
    ) internal returns (uint256 amountOut) {
        // Approve the router to spend the token
        IERC20(tokenIn).approve(address(swapRouter), amountIn);
        
        // Set up swap parameters
        ISwapRouter.ExactInputSingleParams memory params = ISwapRouter.ExactInputSingleParams({
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            fee: fee,
            recipient: address(this), // Receive tokens directly in this contract
            amountIn: amountIn,
            amountOutMinimum: 0, // No slippage protection for simplicity
            sqrtPriceLimitX96: 0 // No price limit
        });
        
        // Execute the swap
        amountOut = swapRouter.exactInputSingle(params);
        
        return amountOut;
    }
    
    // Get aligned ticks based on tick spacing
    function getAlignedTicks(
        int24 tickSpacing,
        int24 requestedLowerTick,
        int24 requestedUpperTick
    ) public pure returns (int24 alignedLowerTick, int24 alignedUpperTick) {
        // Ensure ticks are aligned with spacing
        alignedLowerTick = (requestedLowerTick / tickSpacing) * tickSpacing;
        alignedUpperTick = (requestedUpperTick / tickSpacing) * tickSpacing;
        
        // Apply fixed bounds if outside limits
        if (alignedLowerTick < FIXED_LOWER_TICK) {
            alignedLowerTick = FIXED_LOWER_TICK;
        }
        
        if (alignedUpperTick > FIXED_UPPER_TICK) {
            alignedUpperTick = FIXED_UPPER_TICK;
        }
        
        return (alignedLowerTick, alignedUpperTick);
    }
    
    // Emergency functions
    
    // Allow position owners to recover tokens if an adjustment process has timed out
    function emergencyWithdraw(uint256 tokenId) external {
        require(positionOwners[tokenId] == msg.sender, "Not position owner");
        AdjustmentData storage adjustmentData = pendingAdjustments[tokenId];
        
        // Ensure adjustment is in progress and has timed out
        require(adjustmentData.state != AdjustmentState.NONE, "No adjustment in progress");
        require(block.timestamp > adjustmentData.timestamp + ADJUSTMENT_TIMEOUT, "Timeout not reached");
        
        // Transfer any tokens back to owner
        address token0 = adjustmentData.token0;
        address token1 = adjustmentData.token1;
        
        if (token0 != address(0) && token1 != address(0)) {
            uint256 amount0 = IERC20(token0).balanceOf(address(this));
            uint256 amount1 = IERC20(token1).balanceOf(address(this));
            
            if (amount0 > 0) {
                IERC20(token0).transfer(msg.sender, amount0);
            }
            
            if (amount1 > 0) {
                IERC20(token1).transfer(msg.sender, amount1);
            }
        }
        
        // Clean up the adjustment data
        delete pendingAdjustments[tokenId];
        
        emit AdjustmentFailed(tokenId, "Emergency withdrawal executed");
    }
    
    // Utility functions
    
    // Get current active token ID for a position
    function getCurrentPositionId(uint256 originalTokenId) external view returns (uint256) {
        uint256 currentId = originalTokenId;
        
        while (positionReplacements[currentId] != 0 && activePositions[positionReplacements[currentId]]) {
            currentId = positionReplacements[currentId];
        }
        
        return currentId;
    }
    
    // Get position information
    function getPositionInfo(uint256 tokenId) external view returns (
        address token0,
        address token1,
        uint24 fee,
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity,
        address owner
    ) {
        (
            ,
            ,
            token0,
            token1,
            fee,
            tickLower,
            tickUpper,
            liquidity,
            ,
            ,
            ,
        ) = positionManager.positions(tokenId);
        
        owner = positionOwners[tokenId];
        
        return (token0, token1, fee, tickLower, tickUpper, liquidity, owner);
    }
    
    // Get adjustment status
    function getAdjustmentStatus(uint256 tokenId) external view returns (
        AdjustmentState state,
        address token0,
        address token1,
        uint256 amount0,
        uint256 amount1,
        uint256 timestamp
    ) {
        AdjustmentData storage adjustmentData = pendingAdjustments[tokenId];
        
        return (
            adjustmentData.state,
            adjustmentData.token0,
            adjustmentData.token1,
            adjustmentData.amount0,
            adjustmentData.amount1,
            adjustmentData.timestamp
        );
    }
}
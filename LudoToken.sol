// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/security/Pausable.sol";

/**
 * @title LudoToken
 * @notice ERC20 reward token for the Onchain Ludo ecosystem.
 *         Earned through gameplay, used for tournament entries, cosmetics, and governance.
 */
contract LudoToken is ERC20, ERC20Burnable, Ownable, Pausable {

    uint256 public constant MAX_SUPPLY = 1_000_000_000 * 1e18; // 1 billion tokens
    
    // Reward rates (tokens per action, in wei)
    uint256 public winReward = 100 * 1e18;
    uint256 public participationReward = 10 * 1e18;
    uint256 public captureReward = 5 * 1e18;

    // Authorized minters (game contract, tournament contract)
    mapping(address => bool) public minters;

    // Season tracking
    uint256 public currentSeason;
    mapping(uint256 => uint256) public seasonStartTime;
    mapping(uint256 => uint256) public seasonEndTime;
    mapping(uint256 => mapping(address => uint256)) public seasonPoints;

    event MinterUpdated(address indexed minter, bool authorized);
    event RewardMinted(address indexed player, uint256 amount, string reason);
    event SeasonStarted(uint256 indexed season, uint256 startTime, uint256 endTime);
    event RewardRatesUpdated(uint256 winReward, uint256 participationReward, uint256 captureReward);

    modifier onlyMinter() {
        require(minters[msg.sender], "Not authorized minter");
        _;
    }

    constructor() ERC20("Ludo Token", "LUDO") Ownable() {
        // Initial allocation: 10% to deployer for liquidity/team
        _mint(msg.sender, (MAX_SUPPLY * 10) / 100);
    }

    /**
     * @notice Mint reward tokens to a player
     * @param _to Player address
     * @param _amount Token amount
     * @param _reason Reason for reward (for event logging)
     */
    function mintReward(
        address _to, 
        uint256 _amount, 
        string calldata _reason
    ) external onlyMinter whenNotPaused {
        require(totalSupply() + _amount <= MAX_SUPPLY, "Max supply exceeded");
        _mint(_to, _amount);
        emit RewardMinted(_to, _amount, _reason);
    }

    /**
     * @notice Batch mint rewards (gas efficient for post-match distribution)
     * @param _players Array of player addresses
     * @param _amounts Array of token amounts
     */
    function batchMintRewards(
        address[] calldata _players,
        uint256[] calldata _amounts
    ) external onlyMinter whenNotPaused {
        require(_players.length == _amounts.length, "Length mismatch");
        
        uint256 totalMint = 0;
        for (uint256 i = 0; i < _amounts.length; i++) {
            totalMint += _amounts[i];
        }
        require(totalSupply() + totalMint <= MAX_SUPPLY, "Max supply exceeded");

        for (uint256 i = 0; i < _players.length; i++) {
            if (_players[i] != address(0) && _amounts[i] > 0) {
                _mint(_players[i], _amounts[i]);
            }
        }
    }

    /**
     * @notice Record season points for a player
     */
    function addSeasonPoints(
        address _player, 
        uint256 _points
    ) external onlyMinter {
        require(
            block.timestamp >= seasonStartTime[currentSeason] &&
            block.timestamp <= seasonEndTime[currentSeason],
            "No active season"
        );
        seasonPoints[currentSeason][_player] += _points;
    }

    // ═══════════════════════════════════════════════════════
    // ADMIN
    // ═══════════════════════════════════════════════════════

    function setMinter(address _minter, bool _authorized) external onlyOwner {
        minters[_minter] = _authorized;
        emit MinterUpdated(_minter, _authorized);
    }

    function setRewardRates(
        uint256 _winReward,
        uint256 _participationReward,
        uint256 _captureReward
    ) external onlyOwner {
        winReward = _winReward;
        participationReward = _participationReward;
        captureReward = _captureReward;
        emit RewardRatesUpdated(_winReward, _participationReward, _captureReward);
    }

    function startSeason(uint256 _duration) external onlyOwner {
        if (currentSeason > 0) {
            require(block.timestamp > seasonEndTime[currentSeason], "Current season active");
        }
        currentSeason++;
        seasonStartTime[currentSeason] = block.timestamp;
        seasonEndTime[currentSeason] = block.timestamp + _duration;
        emit SeasonStarted(currentSeason, block.timestamp, block.timestamp + _duration);
    }

    function pause() external onlyOwner { _pause(); }
    function unpause() external onlyOwner { _unpause(); }
}

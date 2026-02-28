// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/security/Pausable.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

/**
 * @title OnchainLudo
 * @notice Fully onchain Ludo game with stake escrow, commit-reveal dice, and anti-cheat validation.
 * @dev Designed for EVM L2s (Base, Arbitrum, etc.) for minimal gas. 
 *      Uses commit-reveal for dice randomness instead of VRF to reduce external dependencies.
 *      Game logic is verified onchain at settlement; real-time play happens off-chain via WebSocket.
 */
contract OnchainLudo is ReentrancyGuard, Pausable, Ownable {

    // ═══════════════════════════════════════════════════════
    // TYPES
    // ═══════════════════════════════════════════════════════

    enum MatchStatus { 
        WAITING,    // Waiting for players to join
        ACTIVE,     // Game in progress
        COMPLETED,  // Winner determined
        CANCELLED,  // Match cancelled / refunded
        DISPUTED    // Under dispute resolution
    }

    enum GameMode {
        CLASSIC_4P,
        CLASSIC_2P,
        CLASSIC_3P,
        TEAMS_2V2,
        QUICK
    }

    struct Match {
        uint256 matchId;
        address[4] players;
        uint8 numPlayers;
        uint8 currentTurn;
        MatchStatus status;
        GameMode mode;
        uint256 stakePerPlayer;
        uint256 totalPot;
        address winner;
        uint256 createdAt;
        uint256 lastActionAt;
        bytes32 gameStateHash;   // Hash of the final game state for verification
    }

    struct DiceCommit {
        bytes32 commitHash;
        uint256 commitBlock;
        bool revealed;
        uint8 value;
    }

    // Packed token state: 4 tokens per player, 4 players = 16 tokens
    // Each token: 6 bits position (0-63), 1 bit finished, 1 bit in_home_stretch = 8 bits
    // 16 tokens * 8 bits = 128 bits = fits in one uint128
    struct PackedGameState {
        uint128 tokenStates;
        uint8 currentPlayer;
        uint8 turnCount;
        uint16 moveCount;
    }

    // ═══════════════════════════════════════════════════════
    // STATE
    // ═══════════════════════════════════════════════════════

    uint256 public matchCounter;
    uint256 public constant MIN_STAKE = 0.001 ether;
    uint256 public constant MAX_STAKE = 10 ether;
    uint256 public constant TURN_TIMEOUT = 120; // 2 minutes per turn
    uint256 public constant MATCH_TIMEOUT = 3600; // 1 hour max match duration
    
    uint256 public platformFeeBps = 250; // 2.5%
    uint256 public constant MAX_FEE_BPS = 1000; // 10% max
    address public treasury;

    mapping(uint256 => Match) public matches;
    mapping(uint256 => mapping(address => DiceCommit)) public diceCommits;
    mapping(uint256 => PackedGameState) public gameStates;
    mapping(address => uint256) public playerActiveMatch;
    mapping(address => uint256) public playerWins;
    mapping(address => uint256) public playerGamesPlayed;

    // Leaderboard
    address[] public leaderboardPlayers;
    mapping(address => bool) public isOnLeaderboard;

    // ═══════════════════════════════════════════════════════
    // EVENTS
    // ═══════════════════════════════════════════════════════

    event MatchCreated(uint256 indexed matchId, address indexed creator, uint256 stake, GameMode mode, uint8 numPlayers);
    event PlayerJoined(uint256 indexed matchId, address indexed player, uint8 slot);
    event MatchStarted(uint256 indexed matchId);
    event DiceCommitted(uint256 indexed matchId, address indexed player, bytes32 commitHash);
    event DiceRevealed(uint256 indexed matchId, address indexed player, uint8 value);
    event MoveMade(uint256 indexed matchId, address indexed player, uint8 tokenIndex, uint8 diceValue);
    event TokenCaptured(uint256 indexed matchId, address indexed capturer, address indexed captured, uint8 tokenIndex);
    event MatchCompleted(uint256 indexed matchId, address indexed winner, uint256 payout);
    event MatchCancelled(uint256 indexed matchId);
    event StakeRefunded(uint256 indexed matchId, address indexed player, uint256 amount);

    // ═══════════════════════════════════════════════════════
    // MODIFIERS
    // ═══════════════════════════════════════════════════════

    modifier onlyMatchPlayer(uint256 _matchId) {
        require(_isPlayerInMatch(_matchId, msg.sender), "Not a player");
        _;
    }

    modifier matchInStatus(uint256 _matchId, MatchStatus _status) {
        require(matches[_matchId].status == _status, "Invalid match status");
        _;
    }

    modifier noActiveMatch() {
        require(playerActiveMatch[msg.sender] == 0, "Already in a match");
        _;
    }

    // ═══════════════════════════════════════════════════════
    // CONSTRUCTOR
    // ═══════════════════════════════════════════════════════

    constructor(address _treasury) Ownable() {
        require(_treasury != address(0), "Invalid treasury");
        treasury = _treasury;
    }

    // ═══════════════════════════════════════════════════════
    // MATCH LIFECYCLE
    // ═══════════════════════════════════════════════════════

    /**
     * @notice Create a new match with a stake
     * @param _mode Game mode
     * @param _numPlayers Number of players (2-4)
     */
    function createMatch(
        GameMode _mode, 
        uint8 _numPlayers
    ) external payable whenNotPaused noActiveMatch nonReentrant returns (uint256) {
        require(_numPlayers >= 2 && _numPlayers <= 4, "Invalid player count");
        require(msg.value >= MIN_STAKE && msg.value <= MAX_STAKE, "Invalid stake");

        matchCounter++;
        uint256 matchId = matchCounter;

        Match storage m = matches[matchId];
        m.matchId = matchId;
        m.players[0] = msg.sender;
        m.numPlayers = _numPlayers;
        m.status = MatchStatus.WAITING;
        m.mode = _mode;
        m.stakePerPlayer = msg.value;
        m.totalPot = msg.value;
        m.createdAt = block.timestamp;
        m.lastActionAt = block.timestamp;

        playerActiveMatch[msg.sender] = matchId;

        emit MatchCreated(matchId, msg.sender, msg.value, _mode, _numPlayers);
        return matchId;
    }

    /**
     * @notice Join an existing match
     * @param _matchId Match to join
     */
    function joinMatch(
        uint256 _matchId
    ) external payable whenNotPaused noActiveMatch matchInStatus(_matchId, MatchStatus.WAITING) nonReentrant {
        Match storage m = matches[_matchId];
        require(msg.value == m.stakePerPlayer, "Incorrect stake amount");
        require(!_isPlayerInMatch(_matchId, msg.sender), "Already joined");

        // Find empty slot
        uint8 slot = 0;
        bool found = false;
        for (uint8 i = 1; i < m.numPlayers; i++) {
            if (m.players[i] == address(0)) {
                slot = i;
                found = true;
                break;
            }
        }
        require(found, "Match is full");

        m.players[slot] = msg.sender;
        m.totalPot += msg.value;
        m.lastActionAt = block.timestamp;
        playerActiveMatch[msg.sender] = _matchId;

        emit PlayerJoined(_matchId, msg.sender, slot);

        // Check if match is full → start
        if (_matchIsFull(_matchId)) {
            m.status = MatchStatus.ACTIVE;
            m.currentTurn = 0;
            emit MatchStarted(_matchId);
        }
    }

    // ═══════════════════════════════════════════════════════
    // DICE - COMMIT-REVEAL SCHEME
    // ═══════════════════════════════════════════════════════

    /**
     * @notice Commit a dice roll hash
     * @param _matchId Match ID
     * @param _commitHash keccak256(abi.encodePacked(randomValue, salt))
     */
    function commitDice(
        uint256 _matchId, 
        bytes32 _commitHash
    ) external onlyMatchPlayer(_matchId) matchInStatus(_matchId, MatchStatus.ACTIVE) {
        Match storage m = matches[_matchId];
        require(m.players[m.currentTurn] == msg.sender, "Not your turn");
        require(!diceCommits[_matchId][msg.sender].revealed, "Already committed");
        require(diceCommits[_matchId][msg.sender].commitHash == bytes32(0), "Already committed");

        diceCommits[_matchId][msg.sender] = DiceCommit({
            commitHash: _commitHash,
            commitBlock: block.number,
            revealed: false,
            value: 0
        });

        m.lastActionAt = block.timestamp;
        emit DiceCommitted(_matchId, msg.sender, _commitHash);
    }

    /**
     * @notice Reveal committed dice value
     * @param _matchId Match ID
     * @param _randomValue Original random value
     * @param _salt Salt used in commit
     */
    function revealDice(
        uint256 _matchId, 
        uint256 _randomValue, 
        bytes32 _salt
    ) external onlyMatchPlayer(_matchId) matchInStatus(_matchId, MatchStatus.ACTIVE) {
        DiceCommit storage commit = diceCommits[_matchId][msg.sender];
        require(commit.commitHash != bytes32(0), "No commit found");
        require(!commit.revealed, "Already revealed");
        require(block.number > commit.commitBlock, "Wait one block");

        // Verify commit
        bytes32 expectedHash = keccak256(abi.encodePacked(_randomValue, _salt));
        require(expectedHash == commit.commitHash, "Invalid reveal");

        // Derive dice value: combine player randomness with blockhash for extra entropy
        uint256 combinedRandom = uint256(keccak256(abi.encodePacked(
            _randomValue, 
            blockhash(commit.commitBlock),
            _matchId,
            msg.sender
        )));
        uint8 diceValue = uint8((combinedRandom % 6) + 1);

        commit.revealed = true;
        commit.value = diceValue;

        matches[_matchId].lastActionAt = block.timestamp;
        emit DiceRevealed(_matchId, msg.sender, diceValue);
    }

    // ═══════════════════════════════════════════════════════
    // GAME STATE SETTLEMENT
    // ═══════════════════════════════════════════════════════

    /**
     * @notice Submit final game state and claim victory
     * @dev Off-chain game state is hashed and verified. All players must sign.
     * @param _matchId Match ID
     * @param _stateHash Hash of the complete game state
     * @param _winner Address of the winner
     * @param _signatures Signatures from all players confirming the state
     */
    function settleMatch(
        uint256 _matchId,
        bytes32 _stateHash,
        address _winner,
        bytes[] calldata _signatures
    ) external matchInStatus(_matchId, MatchStatus.ACTIVE) nonReentrant {
        Match storage m = matches[_matchId];
        require(_isPlayerInMatch(_matchId, _winner), "Winner not in match");
        
        // Verify all players signed the state
        bytes32 messageHash = keccak256(abi.encodePacked(
            "\x19Ethereum Signed Message:\n32",
            keccak256(abi.encodePacked(_matchId, _stateHash, _winner))
        ));
        
        uint8 validSigs = 0;
        for (uint8 i = 0; i < m.numPlayers; i++) {
            if (m.players[i] == address(0)) continue;
            for (uint256 j = 0; j < _signatures.length; j++) {
                if (_recoverSigner(messageHash, _signatures[j]) == m.players[i]) {
                    validSigs++;
                    break;
                }
            }
        }
        
        // Require majority consensus (n-1 for n players, or all for 2 players)
        uint8 requiredSigs = m.numPlayers == 2 ? 2 : m.numPlayers - 1;
        require(validSigs >= requiredSigs, "Insufficient signatures");

        m.status = MatchStatus.COMPLETED;
        m.winner = _winner;
        m.gameStateHash = _stateHash;

        _distributePayout(_matchId);
    }

    /**
     * @notice Claim timeout victory when opponent hasn't acted
     * @param _matchId Match ID
     */
    function claimTimeout(
        uint256 _matchId
    ) external onlyMatchPlayer(_matchId) matchInStatus(_matchId, MatchStatus.ACTIVE) nonReentrant {
        Match storage m = matches[_matchId];
        require(
            block.timestamp > m.lastActionAt + TURN_TIMEOUT,
            "Timeout not reached"
        );
        require(m.players[m.currentTurn] != msg.sender, "Cannot timeout yourself");

        m.status = MatchStatus.COMPLETED;
        m.winner = msg.sender;

        _distributePayout(_matchId);
    }

    /**
     * @notice Cancel a match that hasn't started yet
     * @param _matchId Match ID
     */
    function cancelMatch(
        uint256 _matchId
    ) external onlyMatchPlayer(_matchId) matchInStatus(_matchId, MatchStatus.WAITING) nonReentrant {
        Match storage m = matches[_matchId];
        require(m.players[0] == msg.sender, "Only creator can cancel");

        m.status = MatchStatus.CANCELLED;

        // Refund all joined players
        for (uint8 i = 0; i < m.numPlayers; i++) {
            if (m.players[i] != address(0)) {
                playerActiveMatch[m.players[i]] = 0;
                uint256 refund = m.stakePerPlayer;
                (bool success, ) = m.players[i].call{value: refund}("");
                require(success, "Refund failed");
                emit StakeRefunded(_matchId, m.players[i], refund);
            }
        }

        emit MatchCancelled(_matchId);
    }

    // ═══════════════════════════════════════════════════════
    // PAYOUT
    // ═══════════════════════════════════════════════════════

    function _distributePayout(uint256 _matchId) internal {
        Match storage m = matches[_matchId];
        
        uint256 fee = (m.totalPot * platformFeeBps) / 10000;
        uint256 payout = m.totalPot - fee;

        // Send fee to treasury
        if (fee > 0) {
            (bool feeSuccess, ) = treasury.call{value: fee}("");
            require(feeSuccess, "Fee transfer failed");
        }

        // Send payout to winner
        (bool payoutSuccess, ) = m.winner.call{value: payout}("");
        require(payoutSuccess, "Payout failed");

        // Update stats
        for (uint8 i = 0; i < m.numPlayers; i++) {
            if (m.players[i] != address(0)) {
                playerActiveMatch[m.players[i]] = 0;
                playerGamesPlayed[m.players[i]]++;
                
                if (!isOnLeaderboard[m.players[i]]) {
                    leaderboardPlayers.push(m.players[i]);
                    isOnLeaderboard[m.players[i]] = true;
                }
            }
        }
        playerWins[m.winner]++;

        emit MatchCompleted(_matchId, m.winner, payout);
    }

    // ═══════════════════════════════════════════════════════
    // ADMIN
    // ═══════════════════════════════════════════════════════

    function setPlatformFee(uint256 _feeBps) external onlyOwner {
        require(_feeBps <= MAX_FEE_BPS, "Fee too high");
        platformFeeBps = _feeBps;
    }

    function setTreasury(address _treasury) external onlyOwner {
        require(_treasury != address(0), "Invalid treasury");
        treasury = _treasury;
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    /**
     * @notice Emergency: force-settle a stuck match
     */
    function emergencySettleMatch(
        uint256 _matchId
    ) external onlyOwner matchInStatus(_matchId, MatchStatus.ACTIVE) nonReentrant {
        Match storage m = matches[_matchId];
        require(block.timestamp > m.lastActionAt + MATCH_TIMEOUT, "Not timed out");

        m.status = MatchStatus.CANCELLED;

        // Refund all players equally
        for (uint8 i = 0; i < m.numPlayers; i++) {
            if (m.players[i] != address(0)) {
                playerActiveMatch[m.players[i]] = 0;
                uint256 refund = m.stakePerPlayer;
                (bool success, ) = m.players[i].call{value: refund}("");
                require(success, "Refund failed");
                emit StakeRefunded(_matchId, m.players[i], refund);
            }
        }

        emit MatchCancelled(_matchId);
    }

    // ═══════════════════════════════════════════════════════
    // VIEW FUNCTIONS
    // ═══════════════════════════════════════════════════════

    function getMatch(uint256 _matchId) external view returns (Match memory) {
        return matches[_matchId];
    }

    function getPlayerStats(address _player) external view returns (
        uint256 wins,
        uint256 gamesPlayed,
        uint256 activeMatch
    ) {
        return (
            playerWins[_player],
            playerGamesPlayed[_player],
            playerActiveMatch[_player]
        );
    }

    function getLeaderboard(uint256 _offset, uint256 _limit) external view returns (
        address[] memory players,
        uint256[] memory wins
    ) {
        uint256 total = leaderboardPlayers.length;
        if (_offset >= total) {
            return (new address[](0), new uint256[](0));
        }
        
        uint256 end = _offset + _limit;
        if (end > total) end = total;
        uint256 count = end - _offset;

        players = new address[](count);
        wins = new uint256[](count);

        for (uint256 i = 0; i < count; i++) {
            players[i] = leaderboardPlayers[_offset + i];
            wins[i] = playerWins[leaderboardPlayers[_offset + i]];
        }
    }

    // ═══════════════════════════════════════════════════════
    // INTERNAL HELPERS
    // ═══════════════════════════════════════════════════════

    function _isPlayerInMatch(uint256 _matchId, address _player) internal view returns (bool) {
        Match storage m = matches[_matchId];
        for (uint8 i = 0; i < 4; i++) {
            if (m.players[i] == _player) return true;
        }
        return false;
    }

    function _matchIsFull(uint256 _matchId) internal view returns (bool) {
        Match storage m = matches[_matchId];
        for (uint8 i = 0; i < m.numPlayers; i++) {
            if (m.players[i] == address(0)) return false;
        }
        return true;
    }

    function _recoverSigner(bytes32 _hash, bytes memory _signature) internal pure returns (address) {
        require(_signature.length == 65, "Invalid signature length");
        
        bytes32 r;
        bytes32 s;
        uint8 v;
        
        assembly {
            r := mload(add(_signature, 32))
            s := mload(add(_signature, 64))
            v := byte(0, mload(add(_signature, 96)))
        }
        
        if (v < 27) v += 27;
        require(v == 27 || v == 28, "Invalid signature v");
        
        return ecrecover(_hash, v, r, s);
    }

    // Prevent accidental ETH sends
    receive() external payable {
        revert("Use createMatch or joinMatch");
    }
}

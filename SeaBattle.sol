// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/*
 * Sea Battle Game Smart Contract (for Base blockchain)
 * Features:
 * - 2 players, USDC stakes up to 100
 * - On-chain commit-reveal battleship, classic 10x10 grid
 * - Winner gets both stakes minus 10% protocol fee
 * - Resignation possible: first to resign pays 50% fee, opponent gets fee
 * - 30 day timeout - all funds go to treasury if no winner
 */

interface IERC20 {
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function transfer(address to, uint256 amount) external returns (bool);
}

contract SeaBattle {
    struct Game {
        address player1;
        address player2;
        uint256 stake1;
        uint256 stake2;
        bytes32 boardCommit1; // hash of board by player1
        bytes32 boardCommit2;
        bool boardRevealed1;
        bool boardRevealed2;
        bytes board1; // revealed board layout, can be empty until reveal
        bytes board2;
        uint8 turn; // 1 for player1, 2 for player2
        uint256 createdAt;
        uint256 resignedPlayer; // 1 if player1, 2 if player2, 0 none
        bool finished;
        address winner;
        uint256 movesCount1;
        uint256 movesCount2;
        mapping(uint256 => bool) moves1; // moves by player1
        mapping(uint256 => bool) moves2;
    }

    address public immutable usdc = 0x833589fcd6edb6e08f4c7c32d4f71b54bda02913;
    address public immutable treasury = 0x019AAa7EEEaebA878C53Ab0b3c5696e1Db469f47;
    uint256 public constant maxStake = 100 * 1e6; // 100 USDC (USDC has 6 decimals)
    uint256 public constant feePercent = 10;
    uint256 public constant resignFeePercent = 50;
    uint256 public constant gameTimeout = 30 days;
    uint8 public constant boardSize = 10;

    uint256 public gameIdCounter;
    mapping(uint256 => Game) public games;

    event GameCreated(uint256 indexed gameId, address indexed player1, uint256 stake);
    event GameJoined(uint256 indexed gameId, address indexed player2, uint256 stake);
    event BoardCommitted(uint256 indexed gameId, address indexed player);
    event MovePlayed(uint256 indexed gameId, address indexed player, uint8 x, uint8 y);
    event BoardRevealed(uint256 indexed gameId, address indexed player);
    event PlayerResigned(uint256 indexed gameId, address indexed player, uint256 feePaid, address receiver);
    event WinnerDeclared(uint256 indexed gameId, address indexed winner, uint256 amountWon, uint256 protocolFee);
    event GameTimeoutTreasury(uint256 indexed gameId, uint256 amountSent);

    modifier onlyPlayer(uint256 gameId) {
        require(msg.sender == games[gameId].player1 || msg.sender == games[gameId].player2, "Not a player");
        _;
    }

    modifier gameActive(uint256 gameId) {
        require(!games[gameId].finished, "Game finished");
        _;
    }

    // --- Game Flow ---

    function createGame(uint256 stake, bytes32 boardCommit) external returns (uint256) {
        require(stake <= maxStake, "Stake too high");
        IERC20(usdc).transferFrom(msg.sender, address(this), stake);

        gameIdCounter++;
        uint256 gameId = gameIdCounter;
        Game storage g = games[gameId];
        g.player1 = msg.sender;
        g.stake1 = stake;
        g.boardCommit1 = boardCommit;
        g.createdAt = block.timestamp;
        g.turn = 2; // Player 2's turn to join

        emit GameCreated(gameId, msg.sender, stake);
        emit BoardCommitted(gameId, msg.sender);
        return gameId;
    }

    function joinGame(uint256 gameId, uint256 stake, bytes32 boardCommit) external gameActive(gameId) {
        Game storage g = games[gameId];
        require(g.player2 == address(0), "Already joined");
        require(stake <= maxStake, "Stake too high");
        require(msg.sender != g.player1, "Cannot join own game");
        IERC20(usdc).transferFrom(msg.sender, address(this), stake);

        g.player2 = msg.sender;
        g.stake2 = stake;
        g.boardCommit2 = boardCommit;
        g.turn = 1; // Player 1 starts after both joined

        emit GameJoined(gameId, msg.sender, stake);
        emit BoardCommitted(gameId, msg.sender);
    }

    // --- Commit-Reveal Board Setup ---
    // Board representation and commitment: player creates a byte array (ship placement) and commits keccak256(board + nonce)
    // At the end, player reveals board + nonce, contract verifies hash

    function revealBoard(uint256 gameId, bytes calldata board, bytes32 nonce) external gameActive(gameId) onlyPlayer(gameId) {
        require(board.length == boardSize * boardSize, "Invalid board size");

        Game storage g = games[gameId];
        if (msg.sender == g.player1) {
            require(!g.boardRevealed1, "Already revealed");
            require(keccak256(abi.encodePacked(board, nonce)) == g.boardCommit1, "Commit mismatch");
            g.board1 = board;
            g.boardRevealed1 = true;
        } else {
            require(!g.boardRevealed2, "Already revealed");
            require(keccak256(abi.encodePacked(board, nonce)) == g.boardCommit2, "Commit mismatch");
            g.board2 = board;
            g.boardRevealed2 = true;
        }
        emit BoardRevealed(gameId, msg.sender);
    }

    // --- Gameplay ---

    // Board cell indices: x*10 + y for 10x10 board. Players alternate moves.
    // Only valid moves (never repeated) are allowed.

    function playMove(uint256 gameId, uint8 x, uint8 y) external gameActive(gameId) onlyPlayer(gameId) {
        require(x < boardSize && y < boardSize, "Out of bounds");
        Game storage g = games[gameId];
        require(g.player2 != address(0), "Game not started");
        require(g.boardRevealed1 && g.boardRevealed2, "Boards not revealed yet");
        require((g.turn == 1 && msg.sender == g.player1) || (g.turn == 2 && msg.sender == g.player2), "Not your turn");

        uint256 idx = x * boardSize + y;
        if (msg.sender == g.player1) {
            require(!g.moves1[idx], "Already played");
            g.moves1[idx] = true;
            g.movesCount1++;
            g.turn = 2;
        } else {
            require(!g.moves2[idx], "Already played");
            g.moves2[idx] = true;
            g.movesCount2++;
            g.turn = 1;
        }
        emit MovePlayed(gameId, msg.sender, x, y);
    }

    // --- Declare Winner ---

    // Winner reveals opponent's board - proves all ships are sunk by showing all hits
    // For classic rules, ideally both reveal boards and contract double checks.
    // Here, simplified: after both revealed, anyone can call once proof is clear.

    function declareWinner(uint256 gameId, address winner) external gameActive(gameId) {
        Game storage g = games[gameId];
        require(g.boardRevealed1 && g.boardRevealed2, "Boards not revealed");
        require(winner == g.player1 || winner == g.player2, "Invalid winner");

        // TODO: In production, verify ships and moves hit all opponent's ships.
        // This is simplified; true validation would need full ship encoding & hit check.

        g.winner = winner;
        g.finished = true;

        uint256 totalStake = g.stake1 + g.stake2;
        uint256 fee = (totalStake * feePercent) / 100;
        uint256 payout = totalStake - fee;
        IERC20(usdc).transfer(treasury, fee);
        IERC20(usdc).transfer(winner, payout);

        emit WinnerDeclared(gameId, winner, payout, fee);
    }

    // --- Resignation Flow ---

    function resignGame(uint256 gameId) external gameActive(gameId) onlyPlayer(gameId) {
        Game storage g = games[gameId];
        require(g.player2 != address(0), "Not started");
        require(g.resignedPlayer == 0, "Already resigned");

        uint256 fee;
        address receiver;
        if (msg.sender == g.player1) {
            g.resignedPlayer = 1;
            fee = (g.stake1 * resignFeePercent) / 100;
            receiver = g.player2;
            IERC20(usdc).transfer(receiver, fee);
            IERC20(usdc).transfer(g.player1, g.stake1 - fee);
        } else {
            g.resignedPlayer = 2;
            fee = (g.stake2 * resignFeePercent) / 100;
            receiver = g.player1;
            IERC20(usdc).transfer(receiver, fee);
            IERC20(usdc).transfer(g.player2, g.stake2 - fee);
        }

        g.finished = true;
        emit PlayerResigned(gameId, msg.sender, fee, receiver);
    }

    // --- Timeout Enforcement ---

    function claimTimeout(uint256 gameId) external gameActive(gameId) {
        Game storage g = games[gameId];
        require(block.timestamp > g.createdAt + gameTimeout, "Too early");
        uint256 totalStake = g.stake1 + g.stake2;
        g.finished = true;
        IERC20(usdc).transfer(treasury, totalStake);

        emit GameTimeoutTreasury(gameId, totalStake);
    }
}
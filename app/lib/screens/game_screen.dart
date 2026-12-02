import 'dart:async';

import 'package:beamer/beamer.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:fivecrowns_core/fivecrowns_core.dart' show MeldType;
import 'package:livekit_client/livekit_client.dart' show VideoTrackRenderer, VideoViewFit;
import 'package:wakelock_plus/wakelock_plus.dart';
import '../main.dart' show themeProvider;
import '../providers/providers.dart';
import '../services/websocket_service.dart' show WsConnectionState;
import '../theme/app_theme.dart';
import '../widgets/card_widget.dart';
import '../widgets/tutorial_overlay.dart';
import '../widgets/livekit_controls.dart';
import '../utils/hand_slot_manager.dart';

class GameScreen extends ConsumerStatefulWidget {
  final String gameId;

  const GameScreen({super.key, required this.gameId});

  @override
  ConsumerState<GameScreen> createState() => _GameScreenState();
}

class _GameScreenState extends ConsumerState<GameScreen> {
  // Track selected cards by their index in game.hand (not by string value)
  // This allows selecting duplicate cards like two 7♠
  final Set<int> _selectedCardIndices = {};
  // Track melds by card indices in game.hand
  final List<List<int>> _meldIndices = [];
  bool _showTutorial = false;

  // Lay off target selection
  int? _layOffTargetPlayerIndex;
  int? _layOffTargetMeldIndex;

  // Store provider references for safe dispose
  late final GameProvider _game;
  late final LiveKitProvider _liveKit;

  // Turn timer for nudge feature
  String? _lastCurrentPlayerId;
  DateTime? _turnStartTime;
  bool _canNudge = false;
  Timer? _nudgeTimer;

  // Hand reordering - tracks display order using card strings (null = empty slot)
  // This preserves order across draws/discards since we track by card value, not index
  final HandSlotManager _handSlotManager = HandSlotManager();

  @override
  void initState() {
    super.initState();
    // Store references before any async operations
    _game = ref.read(gameProvider);
    _liveKit = ref.read(liveKitProvider);

    // Keep screen on during game
    WakelockPlus.enable();

    // Start timer to check for nudge eligibility
    _nudgeTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      _checkNudgeEligibility();
    });

    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final auth = ref.read(authProvider);
      _game.setUserId(auth.userId!);
      _game.joinGame(widget.gameId);

      // Connect to LiveKit for audio/video
      final api = ref.read(apiServiceProvider);
      _liveKit.connect(
            api: api,
            gameId: widget.gameId,
          );

      // Show tutorial on first play
      if (await TutorialOverlay.shouldShow()) {
        setState(() => _showTutorial = true);
      }
    });
  }

  void _checkNudgeEligibility() {
    final game = ref.read(gameProvider);
    final currentPlayerId = game.currentPlayerId;
    final auth = ref.read(authProvider);

    // Reset timer if turn changed
    if (currentPlayerId != _lastCurrentPlayerId) {
      _lastCurrentPlayerId = currentPlayerId;
      _turnStartTime = DateTime.now();
      if (_canNudge) {
        setState(() => _canNudge = false);
      }
    }

    // Check if 10 seconds have passed and it's not our turn
    if (_turnStartTime != null &&
        currentPlayerId != null &&
        currentPlayerId != auth.userId &&
        !_canNudge) {
      final elapsed = DateTime.now().difference(_turnStartTime!);
      if (elapsed.inSeconds >= 10) {
        setState(() => _canNudge = true);
      }
    }
  }

  /// Get list of slot contents (card index or -1 for empty)
  /// Delegates to HandSlotManager for proper duplicate card handling
  List<int> _getHandSlotContents(List<String> hand) {
    return _handSlotManager.getSlotContents(hand);
  }

  /// Get the wild rank name for a given round number
  String _getWildRankName(int roundNumber) {
    final wildValue = roundNumber + 2; // Round 1 = 3s, Round 4 = 6s, etc.
    return switch (wildValue) {
      3 => '3',
      4 => '4',
      5 => '5',
      6 => '6',
      7 => '7',
      8 => '8',
      9 => '9',
      10 => '10',
      11 => 'J',
      12 => 'Q',
      13 => 'K',
      _ => '?',
    };
  }

  /// Swap/move cards in slots (visual only - doesn't affect server state)
  /// If target slot is empty, card moves there. If target has card, they swap.
  void _swapSlots(int fromSlotIndex, int toSlotIndex) {
    if (fromSlotIndex == toSlotIndex) return;
    setState(() {
      _handSlotManager.swapSlots(fromSlotIndex, toSlotIndex);
    });
  }

  /// Add an empty slot after the given index
  void _addEmptySlotAfter(int slotIndex) {
    setState(() {
      _handSlotManager.addEmptySlotAfter(slotIndex);
    });
  }

  /// Remove empty slot at index (only if empty)
  void _removeEmptySlot(int slotIndex) {
    setState(() {
      _handSlotManager.removeEmptySlot(slotIndex);
    });
  }

  /// Reconnect WebSocket and LiveKit after error dismissal
  Future<void> _reconnectAfterError() async {
    final game = ref.read(gameProvider);
    game.clearError();

    // Reconnect WebSocket
    game.joinGame(widget.gameId);

    // Reconnect LiveKit
    final api = ref.read(apiServiceProvider);
    final liveKit = ref.read(liveKitProvider);
    await liveKit.disconnect();
    liveKit.connect(
      api: api,
      gameId: widget.gameId,
    );

    if (mounted) {
      _showSnackBar('Reconnecting...');
    }
  }

  /// Show a SnackBar with dynamic margin based on whether action buttons are visible
  void _showSnackBar(String message) {
    final game = ref.read(gameProvider);
    final hasActionButtons = game.isMyTurn && game.turnPhase == 'mustDiscard';
    final bottomMargin = hasActionButtons ? 80.0 : 16.0;

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        behavior: SnackBarBehavior.floating,
        margin: EdgeInsets.only(bottom: bottomMargin, left: 16, right: 16),
      ),
    );
  }

  Future<void> _nudgeActivePlayer() async {
    final game = ref.read(gameProvider);
    final success = await game.nudgePlayer(widget.gameId);
    if (mounted) {
      _showSnackBar(success ? 'Nudge sent!' : 'Failed to nudge');
      if (success) {
        setState(() => _canNudge = false);
        _turnStartTime = DateTime.now(); // Reset timer after nudge
      }
    }
  }

  @override
  void dispose() {
    _nudgeTimer?.cancel();
    WakelockPlus.disable();
    _game.leaveGame();
    // Always disconnect LiveKit when leaving the game screen
    // The end game screen is part of this widget, so dispose only runs when truly leaving
    _liveKit.disconnect();
    super.dispose();
  }

  void _toggleCardSelection(int cardIndex) {
    setState(() {
      if (_selectedCardIndices.contains(cardIndex)) {
        _selectedCardIndices.remove(cardIndex);
      } else {
        _selectedCardIndices.add(cardIndex);
      }
    });
  }

  /// Convert selected card indices to card strings using the game hand
  List<String> _getSelectedCards(List<String> hand) {
    return _selectedCardIndices.map((i) => hand[i]).toList();
  }

  /// Convert meld indices to card strings
  List<List<String>> _getMelds(List<String> hand) {
    return _meldIndices.map((meld) => meld.map((i) => hand[i]).toList()).toList();
  }

  void _createMeldFromSelection() {
    final game = ref.read(gameProvider);
    final hand = game.hand;
    final cardsInMelds = _meldIndices.expand((m) => m).length;
    final cardsRemaining = hand.length - cardsInMelds - _selectedCardIndices.length;

    // Must leave at least 1 card to discard
    if (_selectedCardIndices.length >= 3 && cardsRemaining >= 1) {
      setState(() {
        _meldIndices.add(_selectedCardIndices.toList());
        _selectedCardIndices.clear();
      });
    }
  }

  void _clearMelds() {
    setState(() {
      _meldIndices.clear();
      _selectedCardIndices.clear();
      _layOffTargetPlayerIndex = null;
      _layOffTargetMeldIndex = null;
    });
  }

  void _selectMeldForLayOff(int playerIndex, int meldIndex) {
    setState(() {
      if (_layOffTargetPlayerIndex == playerIndex && _layOffTargetMeldIndex == meldIndex) {
        // Deselect if already selected
        _layOffTargetPlayerIndex = null;
        _layOffTargetMeldIndex = null;
      } else {
        _layOffTargetPlayerIndex = playerIndex;
        _layOffTargetMeldIndex = meldIndex;
      }
    });
  }

  void _layOffCards() {
    final game = ref.read(gameProvider);
    if (_layOffTargetPlayerIndex != null &&
        _layOffTargetMeldIndex != null &&
        _selectedCardIndices.isNotEmpty) {
      final selectedCards = _getSelectedCards(game.hand);
      game.layOff(
            _layOffTargetPlayerIndex!,
            _layOffTargetMeldIndex!,
            selectedCards,
          );
      setState(() {
        _selectedCardIndices.clear();
        _layOffTargetPlayerIndex = null;
        _layOffTargetMeldIndex = null;
      });
    }
  }

  void _layMelds() {
    final game = ref.read(gameProvider);
    if (_meldIndices.isNotEmpty) {
      final melds = _getMelds(game.hand);
      game.layMelds(melds);
      _clearMelds();
    }
  }

  /// Discard a card, automatically laying any valid staged melds first
  void _discardWithAutoLay(String card) {
    final game = ref.read(gameProvider);

    // Auto-lay any valid staged melds before discarding
    if (_meldIndices.isNotEmpty) {
      final melds = _getMelds(game.hand);
      // Only lay melds that are valid
      final validMelds = melds.where((m) => game.isValidMeld(m)).toList();
      if (validMelds.isNotEmpty) {
        game.layMelds(validMelds);
      }
      _clearMelds();
    }

    game.discard(card);
    _selectedCardIndices.clear();
    setState(() {});
  }

  void _goOut(String discardCard) {
    final game = ref.read(gameProvider);
    final melds = _getMelds(game.hand);
    if (game.canGoOut(melds, discardCard)) {
      game.goOut(melds, discardCard);
      _clearMelds();
    } else {
      _showSnackBar('Cannot go out - invalid melds or cards remaining');
    }
  }

  String _getWhoseTurnText(game) {
    final currentPlayerId = game.currentPlayerId;
    if (currentPlayerId == null) return "Waiting...";

    // Find current player
    final players = game.players as List<Map<String, dynamic>>;
    final currentPlayer = players.where((p) => p['id'] == currentPlayerId).firstOrNull;

    if (currentPlayer == null) return "Waiting...";

    final displayName = currentPlayer['displayName'] as String?;
    final username = currentPlayer['username'] as String?;
    var name = displayName ?? username ?? 'Player ${(currentPlayer['seat'] as int? ?? 0) + 1}';
    // Cap name to 10 characters
    if (name.length > 10) {
      name = '${name.substring(0, 9)}…';
    }
    return "$name's turn";
  }

  void _showScoreboard(game) {
    final sortedPlayers = List<Map<String, dynamic>>.from(game.players)
      ..sort((a, b) => (a['score'] as int).compareTo(b['score'] as int));
    final myId = ref.read(authProvider).userId;

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: Row(
          children: [
            const Icon(Icons.leaderboard_rounded),
            const SizedBox(width: 8),
            const Text('Scoreboard'),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: sortedPlayers.asMap().entries.map((entry) {
            final rank = entry.key + 1;
            final player = entry.value;
            final isMe = player['id'] == myId;
            return Container(
              padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 12),
              margin: const EdgeInsets.only(bottom: 4),
              decoration: BoxDecoration(
                color: isMe ? AppTheme.primary.withValues(alpha: 0.1) : null,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                children: [
                  Container(
                    width: 24,
                    height: 24,
                    decoration: BoxDecoration(
                      color: rank == 1 ? AppTheme.success : Theme.of(context).dividerColor,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Center(
                      child: Text(
                        '$rank',
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 12,
                          color: rank == 1 ? Colors.white : null,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      isMe ? 'You' : (player['displayName'] as String? ?? player['username'] as String? ?? 'Player ${(player['seat'] as int) + 1}'),
                      style: TextStyle(
                        fontWeight: isMe ? FontWeight.bold : FontWeight.normal,
                      ),
                    ),
                  ),
                  Text(
                    '${player['score']} pts',
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      color: rank == 1 ? AppTheme.success : null,
                    ),
                  ),
                ],
              ),
            );
          }).toList(),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  void _showPlayersDialog(GameProvider game) {
    final myId = ref.read(authProvider).userId;
    final players = game.players;

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: Row(
          children: const [
            Icon(Icons.people_rounded),
            SizedBox(width: 8),
            Text('Players'),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: players.map((player) {
            final playerId = player['id'] as String;
            final isMe = playerId == myId;
            final isConnected = game.playerConnected[playerId] ?? false;
            final displayName = player['displayName'] as String? ??
                player['username'] as String? ??
                'Player ${(player['seat'] as int) + 1}';
            final canKick = game.canInitiateKickVote(playerId);

            return Container(
              padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 12),
              margin: const EdgeInsets.only(bottom: 4),
              decoration: BoxDecoration(
                color: isMe ? AppTheme.primary.withValues(alpha: 0.1) : null,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                children: [
                  // Connection status indicator
                  Container(
                    width: 10,
                    height: 10,
                    decoration: BoxDecoration(
                      color: isConnected ? Colors.green : Colors.grey,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          isMe ? 'You' : displayName,
                          style: TextStyle(
                            fontWeight: isMe ? FontWeight.bold : FontWeight.normal,
                          ),
                        ),
                        Text(
                          isConnected ? 'Online' : 'Offline',
                          style: TextStyle(
                            fontSize: 12,
                            color: isConnected ? Colors.green : Colors.grey,
                          ),
                        ),
                      ],
                    ),
                  ),
                  // Kick button (only for other players during active game with 3+ players)
                  if (!isMe && canKick)
                    IconButton(
                      icon: const Icon(Icons.person_remove, size: 20),
                      tooltip: 'Initiate kick vote',
                      color: Colors.red,
                      onPressed: () {
                        Navigator.pop(context);
                        _confirmKickVote(playerId, displayName);
                      },
                    ),
                ],
              ),
            );
          }).toList(),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  void _confirmKickVote(String targetUserId, String displayName) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Initiate Kick Vote'),
        content: Text(
          'Are you sure you want to start a vote to kick $displayName from the game?\n\n'
          'All other players must vote YES for the kick to succeed.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () {
              Navigator.pop(context);
              final game = ref.read(gameProvider);
              game.initiateKickVote(targetUserId);
            },
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: const Text('Start Vote'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final game = ref.watch(gameProvider);

    // Clear staged melds when it's no longer our turn (prevents stale UI)
    if (!game.isMyTurn && _meldIndices.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _clearMelds();
        }
      });
    }

    return Scaffold(
      appBar: AppBar(
        titleSpacing: 0,
        title: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: AppTheme.primary.withValues(alpha: 0.15),
            borderRadius: BorderRadius.circular(16),
          ),
          child: Text(
            'Round ${game.roundNumber}/11',
            style: TextStyle(
              fontWeight: FontWeight.w600,
              fontSize: 14,
              color: AppTheme.primary,
            ),
          ),
        ),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          onPressed: () {
            ref.read(gameProvider).leaveGame();
            context.beamToNamed('/games');
          },
        ),
        actions: [
          const SizedBox(width: 8), // Spacing between title and controls
          // LiveKit audio controls (compact)
          LiveKitControls(
            gameId: widget.gameId,
            activePlayerId: game.currentPlayerId,
          ),
          // Overflow menu for less critical actions
          PopupMenuButton<String>(
            icon: const Icon(Icons.more_vert),
            onSelected: (value) {
              switch (value) {
                case 'players':
                  _showPlayersDialog(game);
                  break;
                case 'help':
                  setState(() => _showTutorial = true);
                  break;
                case 'theme':
                  ref.read(themeProvider).toggle();
                  break;
              }
            },
            itemBuilder: (context) => [
              PopupMenuItem(
                value: 'players',
                child: Row(
                  children: const [
                    Icon(Icons.people_outline, size: 20),
                    SizedBox(width: 8),
                    Text('Players'),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'help',
                child: Row(
                  children: const [
                    Icon(Icons.help_outline, size: 20),
                    SizedBox(width: 8),
                    Text('How to play'),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'theme',
                child: Row(
                  children: [
                    Icon(
                      ref.watch(themeProvider).isDark
                          ? Icons.light_mode_outlined
                          : Icons.dark_mode_outlined,
                      size: 20,
                    ),
                    const SizedBox(width: 8),
                    Text(ref.watch(themeProvider).isDark ? 'Light mode' : 'Dark mode'),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
      body: SafeArea(
        child: Stack(
          children: [
            Builder(
              builder: (context) {
                if (game.error != null) {
                  return Center(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Icon(Icons.error_outline, color: Colors.red, size: 48),
                        const SizedBox(height: 16),
                        Text('Error: ${game.error}', style: const TextStyle(color: Colors.red)),
                        const SizedBox(height: 24),
                        ElevatedButton.icon(
                          onPressed: _reconnectAfterError,
                          icon: const Icon(Icons.refresh),
                          label: const Text('Reconnect'),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: AppTheme.primary,
                            foregroundColor: Colors.white,
                          ),
                        ),
                      ],
                    ),
                  );
                }

                if (game.gameStatus == 'lobby') {
                  return const Center(child: Text('Waiting for game to start...'));
                }

                if (game.gameStatus == 'finished') {
                  return _buildGameEndScreen(game);
                }

                return LayoutBuilder(
                  builder: (context, constraints) {
                    if (constraints.maxWidth >= _wideLayoutBreakpoint) {
                      return _buildWideLayout(game);
                    }
                    return _buildCompactLayout(game);
                  },
                );
              },
            ),
            // Tutorial overlay
            if (_showTutorial)
              TutorialOverlay(
                roundNumber: game.roundNumber,
                onDismiss: () => setState(() => _showTutorial = false),
              ),
            // Kick vote dialog overlay
            if (game.shouldShowKickVoteDialog)
              _buildKickVoteOverlay(game),
            // Kicked from game overlay
            if (game.wasKicked)
              _buildKickedOverlay(game),
            // Connection lost overlay
            _buildConnectionOverlay(),
          ],
        ),
      ),
    );
  }

  /// Width at or above which the two-pane desktop layout is used.
  static const double _wideLayoutBreakpoint = 900;

  /// Phone / narrow layout: everything stacked vertically and scrollable,
  /// with the action buttons pinned to the bottom.
  Widget _buildCompactLayout(game) {
    return Column(
      children: [
        // Scrollable content
        Expanded(
          child: SingleChildScrollView(
            child: Column(
              children: [
                // Game info (turn status)
                _buildGameInfo(game),
                // Draw piles and active player video
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // Active player video
                    const ActivePlayerVideo(),
                    const SizedBox(width: 16),
                    // Draw piles
                    _buildDrawPiles(game),
                  ],
                ),
                // Table melds (all players' melds - for lay off)
                _buildTableMelds(game),
                // My melds staging area
                if (_meldIndices.isNotEmpty) _buildMeldsStaging(game),
                // My hand
                _buildMyHand(game),
              ],
            ),
          ),
        ),
        // Action buttons (fixed at bottom)
        _buildActionButtons(game),
      ],
    );
  }

  /// Desktop / wide layout: table on the left (video, draw piles, table
  /// melds), my hand and actions on the right. Content is capped at a
  /// comfortable max width and centered so it doesn't sprawl on huge screens.
  Widget _buildWideLayout(game) {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1400),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Left pane: the table
            Expanded(
              flex: 5,
              child: Column(
                children: [
                  _buildGameInfo(game),
                  Expanded(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.symmetric(vertical: 16),
                      child: Column(
                        children: [
                          Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              const ActivePlayerVideo(width: 240, height: 320),
                              const SizedBox(width: 24),
                              _buildDrawPiles(game),
                            ],
                          ),
                          const SizedBox(height: 16),
                          _buildTableMelds(game, wrap: true),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            VerticalDivider(width: 1, color: Theme.of(context).dividerColor),
            // Right pane: my hand
            Expanded(
              flex: 6,
              child: Column(
                children: [
                  Expanded(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.all(8),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (_meldIndices.isNotEmpty) _buildMeldsStaging(game),
                          _buildMyHand(game),
                        ],
                      ),
                    ),
                  ),
                  _buildActionButtons(game),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildKickVoteOverlay(GameProvider game) {
    final vote = game.activeKickVote;
    if (vote == null) return const SizedBox.shrink();

    return Container(
      color: Colors.black.withValues(alpha: 0.7),
      child: Center(
        child: Card(
          margin: const EdgeInsets.all(32),
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.how_to_vote, size: 48, color: Colors.orange),
                const SizedBox(height: 16),
                Text(
                  'Vote to Kick',
                  style: Theme.of(context).textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  '${vote.initiatorDisplayName} wants to kick ${vote.targetDisplayName}',
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 16),
                Text(
                  'Votes: ${vote.votesFor}/${vote.votesNeeded} needed',
                  style: const TextStyle(fontWeight: FontWeight.w500),
                ),
                const SizedBox(height: 8),
                StreamBuilder(
                  stream: Stream.periodic(const Duration(seconds: 1)),
                  builder: (context, _) {
                    final remaining = vote.timeRemaining;
                    final seconds = remaining.inSeconds.clamp(0, 60);
                    return Text(
                      'Time remaining: ${seconds}s',
                      style: TextStyle(
                        color: seconds < 10 ? Colors.red : null,
                        fontWeight: seconds < 10 ? FontWeight.bold : null,
                      ),
                    );
                  },
                ),
                const SizedBox(height: 24),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    ElevatedButton.icon(
                      onPressed: () => game.voteOnKick(false),
                      icon: const Icon(Icons.close),
                      label: const Text('Keep'),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.green,
                        foregroundColor: Colors.white,
                      ),
                    ),
                    const SizedBox(width: 16),
                    ElevatedButton.icon(
                      onPressed: () => game.voteOnKick(true),
                      icon: const Icon(Icons.person_remove),
                      label: const Text('Kick'),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.red,
                        foregroundColor: Colors.white,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildKickedOverlay(GameProvider game) {
    return Container(
      color: Colors.black.withValues(alpha: 0.85),
      child: Center(
        child: Card(
          margin: const EdgeInsets.all(32),
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.person_off, size: 64, color: Colors.red),
                const SizedBox(height: 16),
                Text(
                  'You Were Kicked',
                  style: Theme.of(context).textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.bold,
                    color: Colors.red,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  game.kickReason ?? 'The other players voted to remove you from the game.',
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 24),
                ElevatedButton(
                  onPressed: () {
                    game.clearKickedStatus();
                    game.leaveGame();
                    context.beamToNamed('/games');
                  },
                  child: const Text('Return to Games'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildConnectionOverlay() {
    final ws = ref.watch(wsServiceProvider);

    return StreamBuilder<WsConnectionState>(
      stream: ws.connectionStateStream,
      initialData: ws.connectionState,
      builder: (context, snapshot) {
        final state = snapshot.data ?? WsConnectionState.disconnected;

        if (state == WsConnectionState.connected) {
          return const SizedBox.shrink();
        }

        return Container(
          color: Colors.black.withValues(alpha: 0.8),
          child: Center(
            child: Card(
              margin: const EdgeInsets.all(32),
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (state == WsConnectionState.reconnecting)
                      const CircularProgressIndicator()
                    else
                      const Icon(Icons.wifi_off, size: 48, color: Colors.orange),
                    const SizedBox(height: 16),
                    Text(
                      state == WsConnectionState.reconnecting
                          ? 'Reconnecting...'
                          : 'Connection Lost',
                      style: Theme.of(context).textTheme.titleLarge?.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      state == WsConnectionState.reconnecting
                          ? 'Please wait while we reconnect to the server.'
                          : 'Unable to connect to the server.',
                      textAlign: TextAlign.center,
                    ),
                    if (state == WsConnectionState.disconnected) ...[
                      const SizedBox(height: 24),
                      ElevatedButton.icon(
                        onPressed: _reconnectAfterError,
                        icon: const Icon(Icons.refresh),
                        label: const Text('Reconnect'),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppTheme.primary,
                          foregroundColor: Colors.white,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildGameInfo(game) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Column(
        children: [
          // Last action log
          if (game.lastAction != null)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              margin: const EdgeInsets.only(bottom: 8),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.surface,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Theme.of(context).dividerColor),
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.history_rounded,
                    size: 16,
                    color: Theme.of(context).textTheme.bodySmall?.color,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      game.lastAction!,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        fontStyle: FontStyle.italic,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  GestureDetector(
                    onTap: () => _showGameLog(game),
                    child: Icon(
                      Icons.expand_more_rounded,
                      size: 18,
                      color: Theme.of(context).textTheme.bodySmall?.color,
                    ),
                  ),
                ],
              ),
            ),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (game.isFinalTurnPhase)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                  margin: const EdgeInsets.only(right: 12),
                  decoration: BoxDecoration(
                    color: AppTheme.warning,
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: const Text(
                    'FINAL TURNS',
                    style: TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w700,
                      fontSize: 12,
                      letterSpacing: 0.5,
                    ),
                  ),
                ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                decoration: BoxDecoration(
                  color: game.isMyTurn
                      ? AppTheme.success.withValues(alpha: 0.15)
                      : Theme.of(context).colorScheme.surface,
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(
                    color: game.isMyTurn ? AppTheme.success : Theme.of(context).dividerColor,
                  ),
                ),
                child: Text(
                  game.isMyTurn
                      ? "Your turn: ${game.turnPhase == 'mustDraw' ? 'Draw' : 'Discard'}"
                      : _getWhoseTurnText(game),
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: game.isMyTurn ? AppTheme.success : Theme.of(context).textTheme.bodySmall?.color,
                  ),
                ),
              ),
              // Nudge button (appears after 10 seconds when not my turn)
              if (_canNudge && !game.isMyTurn)
                Padding(
                  padding: const EdgeInsets.only(left: 8),
                  child: ElevatedButton.icon(
                    onPressed: _nudgeActivePlayer,
                    icon: const Icon(Icons.notifications_active, size: 16),
                    label: const Text('Nudge'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.orange,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                      minimumSize: Size.zero,
                      textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  void _showGameLog(game) {
    showModalBottomSheet(
      context: context,
      builder: (context) => Container(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.history_rounded),
                const SizedBox(width: 8),
                const Text(
                  'Game Log',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const Spacer(),
                IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () => Navigator.pop(context),
                ),
              ],
            ),
            const Divider(),
            Expanded(
              child: ListView.builder(
                reverse: true,
                itemCount: game.gameLog.length,
                itemBuilder: (context, index) {
                  final reversedIndex = game.gameLog.length - 1 - index;
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Text(
                      game.gameLog[reversedIndex],
                      style: TextStyle(
                        color: index == 0
                            ? Theme.of(context).textTheme.bodyLarge?.color
                            : Theme.of(context).textTheme.bodySmall?.color,
                        fontWeight: index == 0 ? FontWeight.w500 : FontWeight.normal,
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDrawPiles(game) {
    final canDraw = game.isMyTurn && game.turnPhase == 'mustDraw';

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          // Stock pile
          GestureDetector(
            onTap: canDraw ? () => game.drawFromStock() : null,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 200),
              width: 64,
              height: 88,
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [
                    AppTheme.primary,
                    AppTheme.primary.withValues(alpha: 0.8),
                  ],
                ),
                borderRadius: BorderRadius.circular(AppTheme.radiusMd),
                border: canDraw
                    ? Border.all(color: AppTheme.accent, width: 3)
                    : null,
                boxShadow: [
                  BoxShadow(
                    color: AppTheme.primary.withValues(alpha: 0.3),
                    blurRadius: canDraw ? 16 : 8,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: Center(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const Icon(Icons.layers_rounded, color: Colors.white, size: 24),
                    const SizedBox(height: 4),
                    Text(
                      '${game.stockCount}',
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.w700,
                        fontSize: 16,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(width: 16),
          // Discard pile
          GestureDetector(
            onTap: canDraw && game.discardTop != null
                ? () => game.drawFromDiscard()
                : null,
            child: game.discardTop != null
                ? CardWidget(
                    cardCode: game.discardTop!,
                    isSelected: false,
                    highlighted: canDraw,
                  )
                : Container(
                    width: 64,
                    height: 88,
                    decoration: BoxDecoration(
                      color: Theme.of(context).colorScheme.surface,
                      borderRadius: BorderRadius.circular(AppTheme.radiusMd),
                      border: Border.all(
                        color: Theme.of(context).dividerColor,
                        style: BorderStyle.solid,
                      ),
                    ),
                    child: Center(
                      child: Text(
                        'Empty',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildMeldsStaging(game) {
    final melds = _getMelds(game.hand);
    return Container(
      padding: const EdgeInsets.all(8),
      color: Colors.amber.withValues(alpha: 0.2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Text('Staged Melds: ', style: TextStyle(fontWeight: FontWeight.bold)),
              const Spacer(),
              TextButton(
                onPressed: _clearMelds,
                child: const Text('Clear'),
              ),
            ],
          ),
          Wrap(
            children: melds.map((meld) {
              return Container(
                margin: const EdgeInsets.all(4),
                padding: const EdgeInsets.all(4),
                decoration: BoxDecoration(
                  border: Border.all(color: Colors.amber),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: meld.map((c) => SizedBox(
                    width: 30,
                    child: CardWidget(cardCode: c, isSelected: false, small: true),
                  )).toList(),
                ),
              );
            }).toList(),
          ),
        ],
      ),
    );
  }

  Widget _buildTableMelds(game, {bool wrap = false}) {
    final myId = ref.read(authProvider).userId;
    final players = game.players as List<Map<String, dynamic>>;
    final canLayOff = game.isMyTurn &&
        game.turnPhase == 'mustDiscard' &&
        !game.isFinalTurnPhase &&
        _selectedCardIndices.isNotEmpty;

    // Collect all melds from all players
    final allMelds = <({int playerIndex, int meldIndex, List<String> cards, String playerName, bool isMe})>[];

    for (var i = 0; i < players.length; i++) {
      final player = players[i];
      final melds = player['melds'] as List<dynamic>?;
      if (melds == null || melds.isEmpty) continue;

      final isMe = player['id'] == myId;
      final displayName = player['displayName'] as String?;
      final username = player['username'] as String?;
      final name = isMe ? 'You' : (displayName ?? username ?? 'P${(player['seat'] as int) + 1}');

      for (var j = 0; j < melds.length; j++) {
        final meldCards = (melds[j] as List).cast<String>();
        allMelds.add((
          playerIndex: i,
          meldIndex: j,
          cards: meldCards,
          playerName: name,
          isMe: isMe,
        ));
      }
    }

    if (allMelds.isEmpty) {
      return const SizedBox.shrink();
    }

    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface,
        border: Border(
          top: BorderSide(color: Theme.of(context).dividerColor),
          bottom: BorderSide(color: Theme.of(context).dividerColor),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.table_restaurant_rounded, size: 16),
              const SizedBox(width: 4),
              const Text('Table Melds', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
              if (canLayOff) ...[
                const Spacer(),
                Text(
                  'Tap a meld to lay off',
                  style: TextStyle(
                    fontSize: 11,
                    fontStyle: FontStyle.italic,
                    color: AppTheme.primary,
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 4),
          Builder(builder: (context) {
            final meldWidgets = allMelds.map((meld) {
                final isSelected = _layOffTargetPlayerIndex == meld.playerIndex &&
                    _layOffTargetMeldIndex == meld.meldIndex;

                // Check if this meld can be extended with selected cards
                bool canExtend = false;
                if (canLayOff && meld.cards.length >= 3) {
                  // Determine meld type from cards
                  final gameRef = ref.read(gameProvider);
                  final selectedCards = _getSelectedCards(gameRef.hand);
                  try {
                    // Try as run first, then book
                    canExtend = gameRef.canExtendMeld(
                          meld.cards,
                          selectedCards,
                          MeldType.run,
                        ) ||
                        gameRef.canExtendMeld(
                          meld.cards,
                          selectedCards,
                          MeldType.book,
                        );
                  } catch (_) {
                    canExtend = false;
                  }
                }

                return GestureDetector(
                  onTap: canLayOff && canExtend
                      ? () => _selectMeldForLayOff(meld.playerIndex, meld.meldIndex)
                      : null,
                  child: Container(
                    margin: const EdgeInsets.only(right: 8),
                    padding: const EdgeInsets.all(4),
                    decoration: BoxDecoration(
                      color: isSelected
                          ? AppTheme.primary.withValues(alpha: 0.2)
                          : (canExtend && canLayOff
                              ? Colors.orange.withValues(alpha: 0.1)
                              : null),
                      border: Border.all(
                        color: isSelected
                            ? AppTheme.primary
                            : (canExtend && canLayOff
                                ? Colors.orange
                                : (meld.isMe ? Colors.green : Theme.of(context).dividerColor)),
                        width: isSelected ? 2 : 1,
                      ),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(bottom: 2, left: 2),
                          child: Text(
                            meld.playerName,
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
                              color: meld.isMe ? Colors.green : Theme.of(context).textTheme.bodySmall?.color,
                            ),
                          ),
                        ),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: meld.cards.map((c) => SizedBox(
                                width: 28,
                                child: CardWidget(cardCode: c, isSelected: false, small: true),
                              )).toList(),
                        ),
                      ],
                    ),
                  ),
                );
              }).toList();

            if (wrap) {
              return Wrap(runSpacing: 8, children: meldWidgets);
            }
            return SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(children: meldWidgets),
            );
          }),
        ],
      ),
    );
  }

  Widget _buildMyHand(game) {
    // Get indices of cards that are in staged melds
    final indicesInMelds = _meldIndices.expand((m) => m).toSet();
    final hand = game.hand as List<String>;

    // Get slot contents (hand index or -1 for empty)
    final slotContents = _getHandSlotContents(hand);

    // Count actual cards (not in melds)
    final cardCount = slotContents.where((i) => i != -1 && !indicesInMelds.contains(i)).length;

    final myScore = game.scores[ref.read(authProvider).userId] ?? 0;

    return Container(
      padding: const EdgeInsets.all(8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Text('My Hand ($cardCount)', style: const TextStyle(fontWeight: FontWeight.bold)),
              const SizedBox(width: 8),
              // Reorder hint icon
              Tooltip(
                message: 'Long-press drag to swap • Double-tap empty slot to remove',
                child: Icon(
                  Icons.swap_horiz_rounded,
                  size: 16,
                  color: Theme.of(context).textTheme.bodySmall?.color,
                ),
              ),
              // Add empty slot button
              IconButton(
                icon: const Icon(Icons.add_circle_outline, size: 18),
                tooltip: 'Add empty slot',
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(),
                onPressed: () => _addEmptySlotAfter(_handSlotManager.length - 1),
              ),
              const Spacer(),
              // Wild card indicator
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: AppTheme.warning.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: AppTheme.warning.withValues(alpha: 0.3),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.star_rounded,
                      size: 14,
                      color: AppTheme.warning,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      'Wild: ${_getWildRankName(game.roundNumber)}s',
                      style: TextStyle(
                        fontWeight: FontWeight.w500,
                        fontSize: 12,
                        color: AppTheme.warning,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              // Score button - opens scoreboard on tap
              Material(
                color: Colors.transparent,
                child: InkWell(
                  onTap: () => _showScoreboard(game),
                  borderRadius: BorderRadius.circular(16),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    decoration: BoxDecoration(
                      color: AppTheme.primary.withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(
                        color: AppTheme.primary.withValues(alpha: 0.3),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.leaderboard_rounded,
                          size: 18,
                          color: AppTheme.primary,
                        ),
                        const SizedBox(width: 6),
                        Text(
                          'Score: $myScore',
                          style: TextStyle(
                            fontWeight: FontWeight.w600,
                            fontSize: 14,
                            color: AppTheme.primary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          // Wrapping hand layout with slots (cards + empty spaces)
          Wrap(
            spacing: 4,
            runSpacing: 4,
            children: List.generate(slotContents.length, (slotIndex) {
              final handIndex = slotContents[slotIndex];
              final isEmptySlot = handIndex == -1;
              final isInMeld = !isEmptySlot && indicesInMelds.contains(handIndex);

              // Skip cards that are in staged melds
              if (isInMeld) return const SizedBox.shrink();

              final card = isEmptySlot ? null : hand[handIndex];
              final isSelected = !isEmptySlot && _selectedCardIndices.contains(handIndex);

              return DragTarget<int>(
                onWillAcceptWithDetails: (details) => details.data != slotIndex,
                onAcceptWithDetails: (details) {
                  _swapSlots(details.data, slotIndex);
                },
                builder: (context, candidateData, rejectedData) {
                  final isDropTarget = candidateData.isNotEmpty;

                  // Empty slot widget
                  if (isEmptySlot) {
                    return GestureDetector(
                      onDoubleTap: () => _removeEmptySlot(slotIndex),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 150),
                        width: 64,
                        height: 88,
                        decoration: BoxDecoration(
                          color: isDropTarget
                              ? AppTheme.primary.withValues(alpha: 0.2)
                              : Theme.of(context).colorScheme.surfaceContainerHighest.withValues(alpha: 0.5),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: isDropTarget
                                ? AppTheme.primary
                                : Theme.of(context).dividerColor,
                            width: isDropTarget ? 2 : 1,
                            style: isDropTarget ? BorderStyle.solid : BorderStyle.solid,
                          ),
                        ),
                        child: Center(
                          child: Icon(
                            Icons.add,
                            size: 24,
                            color: isDropTarget
                                ? AppTheme.primary
                                : Theme.of(context).dividerColor,
                          ),
                        ),
                      ),
                    );
                  }

                  // Card widget (draggable)
                  return LongPressDraggable<int>(
                    data: slotIndex,
                    delay: const Duration(milliseconds: 150),
                    feedback: Material(
                      elevation: 8,
                      color: Colors.transparent,
                      child: Transform.scale(
                        scale: 1.1,
                        child: CardWidget(
                          cardCode: card!,
                          isSelected: isSelected,
                        ),
                      ),
                    ),
                    childWhenDragging: Container(
                      width: 64,
                      height: 88,
                      decoration: BoxDecoration(
                        color: Theme.of(context).colorScheme.surfaceContainerHighest.withValues(alpha: 0.3),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: Theme.of(context).dividerColor),
                      ),
                    ),
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 150),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(8),
                        border: isDropTarget
                            ? Border.all(color: AppTheme.primary, width: 2)
                            : null,
                      ),
                      child: GestureDetector(
                        onTap: () {
                          if (game.isMyTurn && game.turnPhase == 'mustDiscard') {
                            _toggleCardSelection(handIndex);
                          }
                        },
                        onDoubleTap: () {
                          if (game.isMyTurn && game.turnPhase == 'mustDiscard' && !game.isFinalTurnPhase) {
                            _discardWithAutoLay(card);
                          }
                        },
                        child: CardWidget(
                          cardCode: card,
                          isSelected: isSelected,
                        ),
                      ),
                    ),
                  );
                },
              );
            }),
          ),
        ],
      ),
    );
  }

  Widget _buildActionButtons(game) {
    if (!game.isMyTurn || game.turnPhase != 'mustDiscard') {
      return const SizedBox.shrink();
    }

    final hand = game.hand as List<String>;
    final selectedCards = _getSelectedCards(hand);
    final melds = _getMelds(hand);
    final cardsInMelds = _meldIndices.expand((m) => m).length;
    final cardsRemainingAfterMeld = hand.length - cardsInMelds - _selectedCardIndices.length;

    return Container(
      padding: const EdgeInsets.all(16),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          // Only show Create Meld if it leaves at least 1 card to discard
          if (_selectedCardIndices.length >= 3 &&
              game.isValidMeld(selectedCards) &&
              cardsRemainingAfterMeld >= 1)
            ElevatedButton(
              onPressed: _createMeldFromSelection,
              child: const Text('Create Meld'),
            ),
          if (_meldIndices.isNotEmpty)
            ElevatedButton(
              onPressed: _layMelds,
              child: const Text('Lay Melds'),
            ),
          // Lay Off button - when cards selected and meld target selected
          if (_selectedCardIndices.isNotEmpty &&
              _layOffTargetPlayerIndex != null &&
              _layOffTargetMeldIndex != null &&
              !game.isFinalTurnPhase)
            ElevatedButton(
              onPressed: _layOffCards,
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.orange,
              ),
              child: const Text('Lay Off'),
            ),
          if (_selectedCardIndices.length == 1 && !game.isFinalTurnPhase)
            ElevatedButton(
              onPressed: () {
                final card = selectedCards.first;
                if (game.canGoOut(melds, card)) {
                  _goOut(card);
                } else {
                  _discardWithAutoLay(card);
                }
              },
              style: ElevatedButton.styleFrom(
                backgroundColor: game.canGoOut(melds, selectedCards.first) ? Colors.green : null,
              ),
              child: Text(game.canGoOut(melds, selectedCards.first) ? 'Go Out!' : 'Discard'),
            ),
          if (_selectedCardIndices.length == 1 && game.isFinalTurnPhase)
            ElevatedButton(
              onPressed: () {
                _discardWithAutoLay(selectedCards.first);
              },
              child: const Text('Discard'),
            ),
        ],
      ),
    );
  }

  Widget _buildGameEndScreen(GameProvider game) {
    final auth = ref.read(authProvider);
    final livekit = ref.watch(liveKitProvider);

    // Safety check for scores
    if (game.scores.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Text('Game Over!', style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold)),
            const SizedBox(height: 16),
            ElevatedButton.icon(
              onPressed: () {
                _liveKit.disconnect();
                context.beamToNamed('/games');
              },
              icon: const Icon(Icons.home),
              label: const Text('Back to Games'),
            ),
          ],
        ),
      );
    }

    final sortedScores = game.scores.entries.toList()
      ..sort((a, b) => a.value.compareTo(b.value));

    // Get other players (not yourself)
    final otherPlayers = game.players
        .where((p) => p['id'] != auth.userId)
        .toList();

    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        children: [
          // Header
          const SizedBox(height: 16),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [AppTheme.primary, AppTheme.primary.withValues(alpha: 0.7)],
              ),
              borderRadius: BorderRadius.circular(16),
            ),
            child: const Text(
              'Game Over!',
              style: TextStyle(
                fontSize: 28,
                fontWeight: FontWeight.bold,
                color: Colors.white,
              ),
            ),
          ),
          const SizedBox(height: 24),

          // Video feeds of other players
          if (otherPlayers.isNotEmpty && livekit.isConnected)
            SizedBox(
              height: 140,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: otherPlayers.length,
                separatorBuilder: (_, __) => const SizedBox(width: 12),
                itemBuilder: (context, index) {
                  final player = otherPlayers[index];
                  final playerId = player['id'] as String;
                  final displayName = player['displayName'] ?? 'Player';
                  final videoTrack = livekit.getAllRemoteVideoTracks()[playerId];

                  return Column(
                    children: [
                      Container(
                        width: 100,
                        height: 100,
                        decoration: BoxDecoration(
                          color: Theme.of(context).colorScheme.surface,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: Theme.of(context).dividerColor),
                        ),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(11),
                          child: videoTrack != null
                              ? VideoTrackRenderer(videoTrack, fit: VideoViewFit.cover)
                              : Center(
                                  child: Icon(
                                    Icons.person,
                                    size: 40,
                                    color: Theme.of(context).disabledColor,
                                  ),
                                ),
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        displayName,
                        style: const TextStyle(fontSize: 12),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  );
                },
              ),
            ),
          const SizedBox(height: 16),

          // Audio controls
          if (livekit.isConnected)
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Container(
                  decoration: BoxDecoration(
                    color: livekit.audioEnabled
                        ? AppTheme.success.withValues(alpha: 0.15)
                        : AppTheme.error.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: IconButton(
                    icon: Icon(
                      livekit.audioEnabled ? Icons.mic : Icons.mic_off,
                      color: livekit.audioEnabled ? AppTheme.success : AppTheme.error,
                    ),
                    onPressed: () => livekit.toggleAudio(),
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  decoration: BoxDecoration(
                    color: livekit.speakerEnabled
                        ? AppTheme.success.withValues(alpha: 0.15)
                        : AppTheme.error.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: IconButton(
                    icon: Icon(
                      livekit.speakerEnabled ? Icons.volume_up : Icons.volume_off,
                      color: livekit.speakerEnabled ? AppTheme.success : AppTheme.error,
                    ),
                    onPressed: () => livekit.toggleSpeaker(),
                  ),
                ),
              ],
            ),
          const SizedBox(height: 24),

          // Final Scores
          Expanded(
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.surface,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: Theme.of(context).dividerColor),
              ),
              child: Column(
                children: [
                  const Text(
                    'Final Scores',
                    style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 16),
                  Expanded(
                    child: ListView.builder(
                      itemCount: sortedScores.length,
                      itemBuilder: (context, index) {
                        final rank = index + 1;
                        final entry = sortedScores[index];
                        final player = game.players.firstWhere(
                          (p) => p['id'] == entry.key,
                          orElse: () => {'displayName': 'Unknown'},
                        );
                        final isWinner = rank == 1;
                        final isYou = entry.key == auth.userId;

                        return Container(
                          margin: const EdgeInsets.symmetric(vertical: 4),
                          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                          decoration: BoxDecoration(
                            color: isWinner
                                ? AppTheme.success.withValues(alpha: 0.15)
                                : isYou
                                    ? AppTheme.primary.withValues(alpha: 0.1)
                                    : null,
                            borderRadius: BorderRadius.circular(8),
                            border: isWinner
                                ? Border.all(color: AppTheme.success, width: 2)
                                : null,
                          ),
                          child: Row(
                            children: [
                              // Rank badge
                              Container(
                                width: 32,
                                height: 32,
                                decoration: BoxDecoration(
                                  color: isWinner ? AppTheme.success : Colors.grey,
                                  shape: BoxShape.circle,
                                ),
                                child: Center(
                                  child: isWinner
                                      ? const Icon(Icons.emoji_events, color: Colors.white, size: 18)
                                      : Text(
                                          '$rank',
                                          style: const TextStyle(
                                            color: Colors.white,
                                            fontWeight: FontWeight.bold,
                                          ),
                                        ),
                                ),
                              ),
                              const SizedBox(width: 12),
                              // Player name
                              Expanded(
                                child: Text(
                                  '${player['displayName'] ?? 'Player'}${isYou ? ' (You)' : ''}',
                                  style: TextStyle(
                                    fontSize: 16,
                                    fontWeight: isWinner || isYou ? FontWeight.bold : FontWeight.normal,
                                  ),
                                ),
                              ),
                              // Score
                              Text(
                                '${entry.value} pts',
                                style: TextStyle(
                                  fontSize: 18,
                                  fontWeight: FontWeight.bold,
                                  color: isWinner ? AppTheme.success : null,
                                ),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),

          // Back to Games button
          SizedBox(
            width: double.infinity,
            child: ElevatedButton.icon(
              onPressed: () {
                _liveKit.disconnect();
                context.beamToNamed('/games');
              },
              icon: const Icon(Icons.home),
              label: const Text('Back to Games'),
              style: ElevatedButton.styleFrom(
                padding: const EdgeInsets.symmetric(vertical: 16),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dart_agent_core/dart_agent_core.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memex/agent/character_agent/character_agent.dart';
import 'package:memex/data/services/agent_activity_service.dart';
import 'package:memex/data/services/character_workspace_service.dart';
import 'package:memex/data/services/file_system_service.dart';
import 'package:memex/domain/models/character_conversation.dart';
import 'package:memex/domain/models/character_initiative.dart';
import 'package:memex/domain/models/character_model.dart';
import 'package:memex/utils/user_storage.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// One scripted model reply: a tool call, or plain text when [tool] is null.
typedef _Reply = ({String? tool, Map<String, dynamic> arguments});

const _Reply _textOnly = (tool: null, arguments: <String, dynamic>{});
const _Reply _stayQuiet = (
  tool: 'StayQuiet',
  arguments: <String, dynamic>{'reason': 'Nothing to add right now.'},
);
const _Reply _speak = (
  tool: 'Speak',
  arguments: <String, dynamic>{
    'messages': ['刚看到。'],
  },
);

/// Distinct non-finishing tool calls (distinct so loop detection stays quiet).
List<_Reply> _memoryLookups(int count) => [
      for (var i = 0; i < count; i++)
        (tool: 'LS', arguments: <String, dynamic>{'path': 'notes_$i'}),
    ];

const _userId = 'finishing_action_user';
const _sourceEventId = 'event-conversation-1';

final _character = CharacterModel(
  id: 'yaoyao',
  name: '瑶瑶',
  tags: const [],
  persona: '她说话平常、轻轻的。',
  enabled: true,
);

final _context = CharacterConversationContext(
  sourceEventId: _sourceEventId,
  now: DateTime.parse('2026-07-13T21:00:00+08:00'),
  incomingMessages: [
    CharacterConversationTurn(
      isFromCharacter: false,
      content: '你在干嘛呢',
      timestamp: DateTime.parse('2026-07-13T20:59:00+08:00'),
    ),
  ],
);

Future<File> _conversationStateFile() async {
  final stateDirectory =
      await FileSystemService.instance.getAgentStateDirectory(_userId);
  final sourceKey =
      sha256.convert(utf8.encode(_sourceEventId)).toString().substring(0, 16);
  return File(
    p.join(
      stateDirectory,
      'character_conversation_${_character.id}_$sourceKey.json',
    ),
  );
}

Future<CharacterConversationDecision> _considerConversation(
  LLMClient client,
) {
  return CharacterAgent.considerConversation(
    userId: _userId,
    character: _character,
    context: _context,
    workspaceService: CharacterWorkspaceService(),
    client: client,
    modelConfig: ModelConfig(model: 'test-model'),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await UserStorage.initL10n();
    final tempRoot = await Directory.systemTemp.createTemp('memex_char_act_');
    addTearDown(() async {
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });
    await FileSystemService.init(tempRoot.path);
    AgentActivityService.setInstance(LocalAgentActivityService.instance);
  });

  test('requires a tool call from a non-Claude client', () async {
    final client = _ScriptedClient([_speak]);

    final decision = await _considerConversation(client);

    expect(decision.action, CharacterConversationAction.speak);
    expect(client.toolChoices, hasLength(1));
    expect(client.toolChoices.single?.mode, ToolChoiceMode.required);
    expect(await (await _conversationStateFile()).exists(), isFalse);
  });

  test('does not force a tool call on a Claude client', () async {
    final client = _ScriptedClaudeClient([_speak]);

    final decision = await _considerConversation(client);

    expect(decision.action, CharacterConversationAction.speak);
    expect(client.toolChoices, [isNull]);
  });

  test('forces a tool call for every client except Claude and Bedrock Claude',
      () {
    expect(
      CharacterAgent.finishingToolChoiceFor(ClaudeClient(apiKey: 'test')),
      isNull,
    );
    expect(
      CharacterAgent.finishingToolChoiceFor(
        BedrockClaudeClient(
          region: 'us-east-1',
          accessKeyId: 'test',
          secretAccessKey: 'test',
        ),
      ),
      isNull,
    );
    expect(
      CharacterAgent.finishingToolChoiceFor(
        ResponsesClient(apiKey: 'test'),
      )?.mode,
      ToolChoiceMode.required,
    );
  });

  test('a text-only answer gets one nudge that names the action tools',
      () async {
    final client = _ScriptedClient([_textOnly, _stayQuiet]);

    final decision = await _considerConversation(client);

    expect(decision.action, CharacterConversationAction.stayQuiet);
    expect(client.callCount, 2);
    final nudge = client.lastUserTexts.last;
    expect(nudge, contains('Speak'));
    expect(nudge, contains('ThinkLater'));
    expect(nudge, contains('StayQuiet'));
    expect(await (await _conversationStateFile()).exists(), isFalse);
  });

  test('still no action after the nudge throws and clears the saved state',
      () async {
    final stateFile = await _conversationStateFile();
    var stateSavedBeforeNudge = false;
    final client = _ScriptedClient(
      [_textOnly, _textOnly],
      onCall: (call) async {
        if (call == 2) stateSavedBeforeNudge = await stateFile.exists();
      },
    );

    await expectLater(
      _considerConversation(client),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('without selecting a conversation action'),
        ),
      ),
    );

    expect(client.callCount, 2);
    expect(stateSavedBeforeNudge, isTrue);
    expect(await stateFile.exists(), isFalse);
  });

  test('running out of turns without an action still gets the nudge', () async {
    final client = _ScriptedClient([..._memoryLookups(10), _stayQuiet]);

    final decision = await _considerConversation(client);

    expect(decision.action, CharacterConversationAction.stayQuiet);
    expect(client.callCount, 11);
    expect(client.lastUserTexts.last, contains('StayQuiet'));
    expect(await (await _conversationStateFile()).exists(), isFalse);
  });

  test('out of turns in both runs throws and clears the saved state', () async {
    final client = _ScriptedClient(_memoryLookups(13));

    await expectLater(_considerConversation(client), throwsStateError);

    expect(client.callCount, 13);
    expect(await (await _conversationStateFile()).exists(), isFalse);
  });

  test('the initiative flow nudges with its own action tools', () async {
    final client = _ScriptedClient([
      _textOnly,
      (
        tool: 'SleepUntil',
        arguments: <String, dynamic>{
          'wake_at': '2026-07-14T09:30:00+08:00',
          'reason': '明早再看看。',
        },
      ),
    ]);

    final decision = await CharacterAgent.considerInitiative(
      userId: _userId,
      character: _character,
      context: CharacterInitiativeContext(
        sourceEventId: 'event-initiative-1',
        factId: 'fact-1',
        now: DateTime.parse('2026-07-13T21:00:00+08:00'),
      ),
      workspaceService: CharacterWorkspaceService(),
      client: client,
      modelConfig: ModelConfig(model: 'test-model'),
    );

    expect(decision.action, CharacterInitiativeAction.sleepUntil);
    expect(client.toolChoices.map((choice) => choice?.mode), [
      ToolChoiceMode.required,
      ToolChoiceMode.required,
    ]);
    expect(client.lastUserTexts.last, contains('SleepUntil'));
  });
}

/// Records what the agent sends and answers with a fixed script.
mixin _ScriptedReplies on LLMClient {
  List<_Reply> get script;
  Future<void> Function(int call)? get onCall;

  final toolChoices = <ToolChoice?>[];
  var lastUserTexts = <String>[];
  var callCount = 0;

  @override
  Future<ModelMessage> generate(
    List<LLMMessage> messages, {
    List<Tool>? tools,
    ToolChoice? toolChoice,
    required ModelConfig modelConfig,
    bool? jsonOutput,
    CancelToken? cancelToken,
  }) async {
    callCount += 1;
    await onCall?.call(callCount);
    toolChoices.add(toolChoice);
    lastUserTexts = [
      for (final message in messages.whereType<UserMessage>())
        for (final part in message.contents.whereType<TextPart>()) part.text,
    ];
    final reply = script[callCount - 1];
    final tool = reply.tool;
    if (tool == null) {
      return ModelMessage(
        model: modelConfig.model,
        stopReason: 'stop',
        textOutput: '嗯，我在呢。',
      );
    }
    expect(tools?.map((value) => value.name), contains(tool));
    return ModelMessage(
      model: modelConfig.model,
      stopReason: 'tool_calls',
      functionCalls: [
        FunctionCall(
          id: 'call-$callCount',
          name: tool,
          arguments: jsonEncode(reply.arguments),
        ),
      ],
    );
  }

  @override
  Future<Stream<StreamingMessage>> stream(
    List<LLMMessage> messages, {
    List<Tool>? tools,
    ToolChoice? toolChoice,
    required ModelConfig modelConfig,
    bool? jsonOutput,
    CancelToken? cancelToken,
  }) {
    throw UnsupportedError('Streaming is not used.');
  }
}

class _ScriptedClient extends LLMClient with _ScriptedReplies {
  _ScriptedClient(this.script, {this.onCall});

  @override
  final List<_Reply> script;
  @override
  final Future<void> Function(int call)? onCall;
}

class _ScriptedClaudeClient extends ClaudeClient with _ScriptedReplies {
  _ScriptedClaudeClient(this.script) : super(apiKey: 'test');

  @override
  final List<_Reply> script;
  @override
  Future<void> Function(int call)? get onCall => null;
}

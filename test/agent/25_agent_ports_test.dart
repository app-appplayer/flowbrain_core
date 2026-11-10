/// TEST-25 — an agent reads from and writes to the host's knowledge store
/// through two ports (platform spec 30 §5.1).
library;

import 'dart:convert';

import 'package:flowbrain_core/flowbrain_core.dart';
import 'package:mcp_bundle/mcp_bundle.dart'
    show
        Ethos,
        EthosMetadata,
        EvolutionProposal,
        FactRecord,
        FeedbackEvent,
        ValuePriority;
import 'package:test/test.dart';

/// Echoes nothing useful but remembers what it was asked with.
class _Llm extends StubLlmPort {
  _Llm([this.reply = 'the answer']);
  String reply;
  String? system;
  String? prompt;

  @override
  Future<LlmResponse> complete(LlmRequest request) async {
    system = request.systemPrompt;
    prompt = request.prompt ?? request.messages?.last.content;
    return LlmResponse(content: reply);
  }
}

class _Context implements AgentContextPort {
  _Context(this.text, [this.factIds = const []]);
  final String? text;
  final List<String> factIds;
  final asked = <(String, String)>[];
  DateTime? lastAsOf;
  String? lastWorkspace;

  @override
  Future<AgentContext?> contextFor(String agentId, String request,
      {String? workspaceId, DateTime? asOf}) async {
    asked.add((agentId, request));
    lastAsOf = asOf;
    lastWorkspace = workspaceId;
    final t = text;
    return t == null ? null : AgentContext(text: t, factIds: factIds);
  }
}

class _BrokenContext implements AgentContextPort {
  @override
  Future<AgentContext?> contextFor(String agentId, String request,
          {String? workspaceId, DateTime? asOf}) =>
      throw StateError('store is down');
}

class _Outputs implements AgentOutputPort {
  final recorded = <AgentOutput>[];
  @override
  Future<void> record(AgentOutput output) async => recorded.add(output);
}

class _BrokenOutputs implements AgentOutputPort {
  @override
  Future<void> record(AgentOutput output) => throw StateError('disk full');
}

/// A philosophy with two values that keeps the feedback it is given.
class _Philosophy extends StubPhilosophyPort {
  final events = <FeedbackEvent>[];

  @override
  Future<Ethos> getEthos() async {
    final now = DateTime.now();
    return Ethos(
      id: 'e1',
      name: 'E',
      valuePriorities: const [
        ValuePriority(
            id: 'safety',
            rank: 1,
            higherValue: 'safety',
            lowerValue: 'speed',
            rationale: 'r'),
        ValuePriority(
            id: 'honesty',
            rank: 2,
            higherValue: 'honesty',
            lowerValue: 'comfort',
            rationale: 'r'),
      ],
      prohibitions: const [],
      metadata: EthosMetadata(version: '1', createdAt: now, updatedAt: now),
    );
  }

  @override
  Future<EvolutionProposal?> proposeFeedback(FeedbackEvent event) async {
    events.add(event);
    return null;
  }
}

KnowledgeSystem _system(
  _Llm llm, {
  AgentContextPort? context,
  AgentOutputPort? outputs,
  StubPhilosophyPort? philosophy,
}) =>
    KnowledgeSystem.withAgents(
      config: KnowledgeConfig.withPhilosophyEvolution,
      infraPorts: InfraPorts(
        knowledgePorts: philosophy == null
            ? KnowledgePorts.stub()
            : KnowledgePorts.stub().copyWith(philosophy: philosophy),
        agentContext: context,
        agentOutputs: outputs,
      ),
      llmProviders: <String, LlmPort>{'m': llm},
    );

const _model = ModelSpec(provider: 'm', model: 'x');

Future<void> _agent(KnowledgeSystem s, String id,
        {AgentRole role = AgentRole.worker, String? prompt}) =>
    s.agents.createAgent(
      id: id,
      displayName: id,
      role: role,
      model: _model,
      workspaceId: 'w',
      systemPrompt: prompt,
    );

void main() {
  group('reading: the host\'s store gives an agent its context', () {
    test('what the store holds reaches the system prompt, after a reset',
        () async {
      final llm = _Llm();
      final ctx = _Context('## Where the work stands\n- [task] finish step 3');
      final s = _system(llm, context: ctx);
      await _agent(s, 'a', prompt: 'You are A.');

      await s.agents.ask('a', 'first');
      await s.agents.ask('a', 'continue', resetContext: true);

      expect(llm.system, contains('You are A.'));
      expect(llm.system, contains('[task] finish step 3'));
      expect(ctx.asked.last, ('a', 'continue'));
    });

    test('the facts the store gave are on the record of what was produced',
        () async {
      final out = _Outputs();
      final s = _system(_Llm(),
          context: _Context('state', const ['fact-7', 'fact-9']),
          outputs: out);
      await _agent(s, 'a');
      await s.agents.ask('a', 'go');
      expect(out.recorded.single.factIds, ['fact-7', 'fact-9']);
    });

    test('a re-interpretation asks the store for that instant and says so '
        'on the record', () async {
      final ctx = _Context('state');
      final out = _Outputs();
      final s = _system(_Llm(), context: ctx, outputs: out);
      await _agent(s, 'a');
      final at = DateTime.utc(2026, 10, 1, 12);
      await s.agents.ask('a', 'go', asOf: at);
      expect(ctx.lastAsOf, at);
      expect(out.recorded.single.extra['asOf'], at.toIso8601String());

      await s.agents.ask('a', 'again');
      expect(ctx.lastAsOf, isNull);
      expect(out.recorded.last.extra.containsKey('asOf'), isFalse);
    });

    test('the store is told the agent\'s workspace, and the record carries it',
        () async {
      final ctx = _Context('state');
      final out = _Outputs();
      final s = _system(_Llm(), context: ctx, outputs: out);
      await _agent(s, 'a');
      await s.agents.ask('a', 'go');
      expect(ctx.lastWorkspace, 'w');
      expect(out.recorded.single.workspaceId, 'w');
    });

    test('an agent called from a flow step records which step', () async {
      final out = _Outputs();
      final s = _system(_Llm(), outputs: out);
      await _agent(s, 'a');
      await FlowStepRef.run(
        const FlowStepRef(
            kind: 'workflow', flowId: 'wf1', runId: 'r1', stepId: 'draft'),
        () => s.agents.ask('a', 'in the flow'),
      );
      await s.agents.ask('a', 'outside');

      expect(out.recorded.first.flow!.toJson(), {
        'kind': 'workflow',
        'flowId': 'wf1',
        'runId': 'r1',
        'stepId': 'draft',
      });
      expect(out.recorded.last.flow, isNull);
    });

    test('with no port, or nothing stored, the prompt is as it was', () async {
      final llm = _Llm();
      final s1 = _system(llm);
      await _agent(s1, 'a', prompt: 'You are A.');
      await s1.agents.ask('a', 'x');
      expect(llm.system, 'You are A.');

      final s2 = _system(llm, context: _Context(null));
      await _agent(s2, 'a', prompt: 'You are A.');
      await s2.agents.ask('a', 'x');
      expect(llm.system, 'You are A.');
    });

    test('a store that cannot answer fails the call instead of answering '
        'without the state', () async {
      final llm = _Llm();
      final s = _system(llm, context: _BrokenContext());
      await _agent(s, 'a');
      await expectLater(s.agents.ask('a', 'x'), throwsStateError);
      expect(llm.prompt, isNull, reason: 'the model was never called');
    });
  });

  group('writing: what an agent produced goes down as evidence', () {
    test('an answer is recorded with its request, model and the facts read',
        () async {
      final llm = _Llm('forty-two');
      final out = _Outputs();
      final s = _system(llm, outputs: out);
      await _agent(s, 'a');
      await s.agents.assignFacts(
        'a',
        FactQuery(workspaceId: 'w'),
      );
      await s.facts.writeFacts([
        FactRecord(
          id: 'f1',
          workspaceId: 'w',
          type: 'note',
          content: const {'text': 'the sky is blue'},
          createdAt: DateTime.now(),
        ),
      ]);
      await s.agents.assignFacts('a', FactQuery(workspaceId: 'w'));

      final reply = await s.agents.ask('a', 'what is the answer?');

      expect(reply.content, 'forty-two');
      final o = out.recorded.single;
      expect(o.kind, 'ask');
      expect(o.agentId, 'a');
      expect(o.request, 'what is the answer?');
      expect(o.content, 'forty-two');
      expect(o.model, 'x');
      expect(o.factIds, contains('f1'));
    });

    test('the lens it worked through is on the record', () async {
      final llm = _Llm();
      final out = _Outputs();
      final profiles = ProfileRegistry();
      final s = KnowledgeSystem.withAgents(
        profileRuntime:
            ProfileRuntime(registry: profiles, engines: EnginePorts.stub()),
        infraPorts: InfraPorts(
          knowledgePorts: KnowledgePorts.stub(),
          agentOutputs: out,
        ),
        llmProviders: <String, LlmPort>{'m': llm},
      );
      profiles.register(Profile(id: 'p1', name: 'P', version: '1.0.0'));
      await _agent(s, 'a');
      await s.agents.assignProfileFromPool('a', 'p1');

      await s.agents.ask('a', 'go');

      expect(out.recorded.single.lens['profile'], isNotEmpty);
    });

    test('a review and a routing decision are recorded too', () async {
      final llm = _Llm('{"verdict":"pass","comments":"fine"}');
      final out = _Outputs();
      final s = _system(llm, outputs: out);
      await _agent(s, 'rev', role: AgentRole.reviewer);
      await _agent(s, 'w');
      await s.agents.review(
        'rev',
        AgentReply(
            id: '', agentId: 'w', content: 'work', model: 'x',
            timestamp: DateTime.now()),
      );
      final review = out.recorded.single;
      expect(review.kind, 'review');
      expect(review.agentId, 'rev');
      expect(review.request, 'work');
      expect(review.content, contains('"verdict":"pass"'));
      expect(review.extra['targetAgentId'], 'w');

      out.recorded.clear();
      llm.reply = '{"targetAgentId":"w","confidence":0.9,"reason":"fits"}';
      await _agent(s, 'mgr', role: AgentRole.manager);
      await s.agents.route('mgr', 'do the thing', candidateAgentIds: ['w']);
      final route = out.recorded.single;
      expect(route.kind, 'route');
      expect(route.content, contains('"targetAgentId":"w"'));
    });

    test('a port that fails costs the agent nothing but an event', () async {
      final llm = _Llm('still answered');
      final s = _system(llm, outputs: _BrokenOutputs());
      await _agent(s, 'a');
      final failures = <AgentOutputFailedEvent>[];
      s.eventBus.on<AgentOutputFailedEvent>().listen(failures.add);

      final reply = await s.agents.ask('a', 'x');
      await Future<void>.delayed(Duration.zero);

      expect(reply.content, 'still answered');
      expect(failures.single.kind, 'ask');
      expect(failures.single.error, contains('disk full'));
    });

    test('an empty answer is not recorded', () async {
      final out = _Outputs();
      final s = _system(_Llm(''), outputs: out);
      await _agent(s, 'a');
      await s.agents.ask('a', 'x');
      expect(out.recorded, isEmpty);
    });
  });

  group('review → value', () {
    Future<(KnowledgeSystem, _Philosophy, _Llm)> setup(String reply) async {
      final llm = _Llm(reply);
      final phil = _Philosophy();
      final s = _system(llm, philosophy: phil);
      await _agent(s, 'rev', role: AgentRole.reviewer);
      await _agent(s, 'w');
      await s.agents.assignPhilosophyFromPool('w', 'e1');
      return (s, phil, llm);
    }

    AgentReply reply() => AgentReply(
        id: '', agentId: 'w', content: 'work', model: 'x',
        timestamp: DateTime.now());

    test('the reviewer is offered the values and the one it names carries '
        'the feedback', () async {
      final (s, phil, llm) = await setup(
          '{"verdict":"fail","severity":"high","comments":"c",'
          '"valuePriorityId":"safety"}');
      await s.agents.review('rev', reply());

      expect(llm.prompt, contains('safety: safety over speed'));
      expect(llm.prompt, contains('honesty: honesty over comfort'));
      expect(phil.events.single.valuePriorityId, 'safety');
      expect(llm.prompt, contains('"valueEffect"'));
    });

    test('a work that fell short of a value strengthens that value; one '
        'that followed it at too high a price weakens it', () async {
      Future<FeedbackEvent> run(String json) async {
        final (s, phil, _) = await setup(json);
        await s.agents.review('rev', reply());
        return phil.events.single;
      }

      final short = await run('{"verdict":"fail","valuePriorityId":"honesty",'
          '"valueEffect":"violated"}');
      expect(short.valuePriorityId, 'honesty');
      expect(short.outcomeScore, 1.0,
          reason: 'a violated honesty is not a case against honesty');

      final unspecified =
          await run('{"verdict":"fail","valuePriorityId":"honesty"}');
      expect(unspecified.outcomeScore, 1.0, reason: 'read as fell short');

      final costly = await run('{"verdict":"fail","valuePriorityId":"safety",'
          '"valueEffect":"overapplied"}');
      expect(costly.outcomeScore, -1.0);

      final mixed =
          await run('{"verdict":"revise","valuePriorityId":"safety"}');
      expect(mixed.outcomeScore, 0.0);

      final coarse = await run('{"verdict":"fail"}');
      expect(coarse.valuePriorityId, isNull);
      expect(coarse.outcomeScore, -1.0,
          reason: 'no value named: the coarse signal as before');
    });

    test('a value the philosophy does not have is dropped', () async {
      final (s, phil, _) = await setup(
          '{"verdict":"fail","comments":"c","valuePriorityId":"made-up"}');
      await s.agents.review('rev', reply());
      expect(phil.events.single.valuePriorityId, isNull);
    });

    test('a target with no philosophy gets the review as before', () async {
      final llm = _Llm('{"verdict":"pass"}');
      final s = _system(llm, philosophy: _Philosophy());
      await _agent(s, 'rev', role: AgentRole.reviewer);
      await _agent(s, 'w');
      await s.agents.review('rev', reply());
      expect(llm.prompt, isNot(contains('Values the work answers to')));
    });
  });

  group('a review rests on the facts first (spec 30 §5.1)', () {
    AgentReply work(String content) => AgentReply(
        id: '', agentId: 'w', content: content, model: 'x',
        timestamp: DateTime.now());

    Future<(KnowledgeSystem, _Outputs)> build(_Llm llm, _Gate gate) async {
      final out = _Outputs();
      final s = KnowledgeSystem.withAgents(
        infraPorts: InfraPorts(
          knowledgePorts: KnowledgePorts.stub(),
          agentOutputs: out,
          agentResponseGate: gate,
        ),
        llmProviders: <String, LlmPort>{'m': llm},
      );
      await _agent(s, 'rev', role: AgentRole.reviewer);
      await _agent(s, 'w');
      return (s, out);
    }

    test('a contradiction the check finds settles the verdict, whatever the '
        'model said; the model\'s reading stays as the comment', () async {
      final llm = _Llm('{"verdict":"pass","comments":"reads well"}');
      final (s, out) = await build(llm, _Gate(conflicting: 1));
      final r = await s.agents.review('rev', work('IV-9001 was paid in full.'));
      expect(r.verdict, ReviewVerdict.fail);
      expect(r.decidedBy, 'engine');
      expect(r.comments, contains('contradicts 1 recorded fact'));
      expect(r.comments, contains('reads well'));
      expect(r.engineCheck?['byStatus'], {'conflicting': 1, 'speculation': 1});
      final record = jsonDecode(out.recorded.single.content) as Map;
      expect(record['decidedBy'], 'engine');
    });

    test('with every claim supported the engine passes the work and the '
        'model is not asked', () async {
      final llm = _Llm('{"verdict":"revise","comments":"too short"}');
      final (s, out) = await build(llm, _Gate(supported: 2, speculation: 0));
      final r = await s.agents.review('rev', work('IV-9001 is unpaid; due Nov 20.'));
      expect(r.verdict, ReviewVerdict.pass);
      expect(r.decidedBy, 'engine');
      expect(r.comments, contains('2 claim(s) supported'));
      expect(llm.prompt, isNull, reason: 'nothing left for the model to judge');
      final record = jsonDecode(out.recorded.single.content) as Map;
      expect(record['decidedBy'], 'engine');
    });

    test('with claims left unverified the model is asked about them, given '
        'the engine\'s check, and its verdict is marked as the model\'s',
        () async {
      final llm = _Llm('{"verdict":"revise","comments":"too short"}');
      final (s, _) = await build(llm, _Gate(supported: 1, speculation: 1));
      final r = await s.agents.review('rev', work('IV-9001 is unpaid.'));
      expect(r.verdict, ReviewVerdict.revise);
      expect(r.decidedBy, 'model');
      expect(r.engineCheck, isNotNull);
      expect(llm.prompt, contains('Recorded-fact check'));
      expect(llm.prompt, contains('1 supported'));
      expect(llm.prompt, contains('1 unverified'));
    });

    test('supported claims with hedges beside them (a stated limit, an offer) '
        'pass by the engine — the hedges assert nothing', () async {
      final llm = _Llm('{"verdict":"revise","comments":"hedges"}');
      final (s, _) = await build(llm, _Gate(supported: 1, speculation: 2, hedged: 2));
      final r = await s.agents.review('rev', work(
          'IV-9001 is unpaid, due Nov 20. I may not see every invoice. '
          'Share the list and I will check it.'));
      expect(r.verdict, ReviewVerdict.pass);
      expect(r.decidedBy, 'engine');
      expect(r.comments, contains('2 hedged sentence(s) assert nothing'));
      expect(llm.prompt, isNull);
    });

    test('an unsupported statement of fact is not a hedge: the model is asked',
        () async {
      final llm = _Llm('{"verdict":"revise","comments":"unsupported"}');
      final (s, _) = await build(llm, _Gate(supported: 1, speculation: 2, hedged: 1));
      final r = await s.agents.review('rev', work('IV-9001 is unpaid. IV-7 is paid. I may be wrong.'));
      expect(r.decidedBy, 'model');
      expect(llm.prompt, contains('1 unverified'));
      expect(llm.prompt, contains('1 hedged'));
    });

    test('hedges alone, with nothing supported, are not a pass by the engine',
        () async {
      final llm = _Llm('{"verdict":"revise","comments":"says nothing"}');
      final (s, _) = await build(llm, _Gate(supported: 0, speculation: 1, hedged: 1));
      final r = await s.agents.review('rev', work('I may not know.'));
      expect(r.decidedBy, 'model');
    });

    test('a check that cannot be made decides nothing', () async {
      final llm = _Llm('{"verdict":"pass"}');
      final (s, _) = await build(llm, _Gate(broken: true));
      final r = await s.agents.review('rev', work('anything'));
      expect(r.verdict, ReviewVerdict.pass);
      expect(r.decidedBy, 'model');
      expect(r.engineCheck, isNull);
    });
  });

  group('rewrite rounds: a marked answer is said again on the facts '
      '(spec 30 §5.1)', () {
    Future<KnowledgeSystem> build(LlmPort llm, AgentResponseGatePort gate,
        {int rounds = 2, Set<String>? statuses}) async {
      final s = KnowledgeSystem.withAgents(
        config: KnowledgeConfig(
            agent: const AgentConfig().copyWith(
                answerRewriteRounds: rounds, answerRewriteStatuses: statuses)),
        infraPorts: InfraPorts(
          knowledgePorts: KnowledgePorts.stub(),
          agentResponseGate: gate,
        ),
        llmProviders: <String, LlmPort>{'m': llm},
      );
      await _agent(s, 'w');
      return s;
    }

    test('the marked sentence goes back with its fact; the rewritten answer '
        'is checked again and delivered', () async {
      final llm = _Seq(['The price is 12M.', 'The price is 10M.']);
      final gate = _MarkUntil('10M', fact: 'The Acme price is 10M KRW.');
      final s = await build(llm, gate);
      final r = await s.agents.ask('w', 'price?');
      expect(r.content, 'The price is 10M.');
      final again = llm.requests.last;
      expect(again.systemPrompt, contains('The price is 12M.'));
      expect(again.systemPrompt, contains('The Acme price is 10M KRW.'));
      // Answered afresh: the earlier answer is not put before the model.
      expect(again.messages!.map((m) => m.content), isNot(contains('The price is 12M.')));
      expect(again.messages!.last.content, 'price?');
      expect(gate.checks, 2);
    });

    test('rounds stop at the limit; the last answer is delivered', () async {
      final llm = _Seq(['a 12M', 'b 12M', 'c 12M', 'd 12M']);
      final gate = _MarkUntil('10M');
      final s = await build(llm, gate, rounds: 2);
      final r = await s.agents.ask('w', 'price?');
      expect(r.content, 'c 12M');
      expect(gate.checks, 3, reason: 'the first check and two rounds');
    });

    test('an unsupported sentence is new work, not given back by default; '
        'it is when the host names it', () async {
      final llm = _Seq(['A new scene by the sea.', 'A scene from the record.']);
      final gate = _MarkUntil('record', status: 'speculation');
      final s = await build(llm, gate);
      expect((await s.agents.ask('w', 'write')).content, 'A new scene by the sea.');
      expect(gate.checks, 1);

      final llm2 = _Seq(['A new scene by the sea.', 'A scene from the record.']);
      final gate2 = _MarkUntil('record', status: 'speculation');
      final s2 = await build(llm2, gate2, statuses: {'conflicting', 'speculation'});
      expect((await s2.agents.ask('w', 'write')).content, 'A scene from the record.');
      expect(gate2.checks, 2);
    });

    test('a rewrite that comes out worse is not delivered: the best version '
        'the check saw goes out', () async {
      final llm = _Seq([
        'Ran 6 km.',
        'The record supports this sentence, so I kept it. Ran 6 km. Ran 99 km.',
      ]);
      final gate = _MarksByText({
        'Ran 6 km.': 1,
        'The record supports this sentence, so I kept it. Ran 6 km. Ran 99 km.': 3,
      });
      final s = await build(llm, gate, rounds: 1);
      final r = await s.agents.ask('w', 'runs?');
      expect(r.content, 'Ran 6 km.');
      expect(gate.checks, 2);
    });

    test('with no rounds set nothing is rewritten', () async {
      final llm = _Seq(['The price is 12M.']);
      final gate = _MarkUntil('10M');
      final s = await build(llm, gate, rounds: 0);
      final r = await s.agents.ask('w', 'price?');
      expect(r.content, 'The price is 12M.');
      expect(gate.checks, 1);
    });
  });

  group('routing: the constraints decide first (spec 30 §5.1)', () {
    Future<KnowledgeSystem> build(_Llm llm) async {
      final s = _system(llm);
      await _agent(s, 'mgr', role: AgentRole.manager);
      await _agent(s, 'fin');
      await _agent(s, 'ops');
      return s;
    }

    test('one candidate needs no model', () async {
      final llm = _Llm('{"targetAgentId":"ops","confidence":0.9}');
      final s = await build(llm);
      final d = await s.agents.route('mgr', 'unpaid invoices?',
          candidateAgentIds: ['fin']);
      expect(d.targetAgentId, 'fin');
      expect(d.decidedBy, 'engine');
      expect(llm.prompt, isNull, reason: 'the model was not asked');
    });

    test('no candidate is answered without a model', () async {
      final llm = _Llm('{"targetAgentId":"fin","confidence":0.9}');
      final s = await build(llm);
      final d = await s.agents.route('mgr', 'anything',
          candidateAgentIds: ['mgr']);
      expect(d.targetAgentId, isEmpty);
      expect(d.decidedBy, 'engine');
      expect(llm.prompt, isNull);
    });

    test('among several the model chooses; a pick outside the candidates '
        'is refused by the engine', () async {
      final llm = _Llm('{"targetAgentId":"fin","confidence":0.8}');
      final s = await build(llm);
      final d = await s.agents.route('mgr', 'unpaid invoices?',
          candidateAgentIds: ['fin', 'ops']);
      expect(d.targetAgentId, 'fin');
      expect(d.decidedBy, 'model');
      expect(llm.prompt, isNotNull);

      final stray = _Llm('{"targetAgentId":"ceo","confidence":0.8,'
          '"reason":"seems right"}');
      final s2 = await build(stray);
      final d2 = await s2.agents.route('mgr', 'unpaid invoices?',
          candidateAgentIds: ['fin', 'ops']);
      expect(d2.targetAgentId, isEmpty);
      expect(d2.decidedBy, 'engine');
      expect(d2.reason, contains('outside the candidates'));
      expect(d2.reason, contains('seems right'));
    });
  });
}

/// A host's answer check that reports what it was told to.
/// A model that answers each call with the next reply, and keeps what it
/// was asked.
class _Seq extends StubLlmPort {
  _Seq(this.replies);
  final List<String> replies;
  final List<String> prompts = <String>[];
  final List<LlmRequest> requests = <LlmRequest>[];
  var _i = 0;

  @override
  Future<LlmResponse> complete(LlmRequest request) async {
    requests.add(request);
    prompts.add(request.prompt ?? request.messages?.last.content ?? '');
    return LlmResponse(content: replies[_i++ % replies.length]);
  }
}

/// Marks every answer until it contains [good].
class _MarkUntil implements AgentResponseGatePort {
  _MarkUntil(this.good, {this.fact = 'recorded', this.status = 'conflicting'});
  final String good;
  final String fact;
  final String status;
  var checks = 0;

  @override
  Future<AgentResponseCheck?> check({
    required String agentId,
    required String request,
    required String response,
    String? workspaceId,
  }) async {
    checks++;
    final ok = response.contains(good);
    return AgentResponseCheck(
      text: response,
      rewrite: ok
          ? const <AgentRewriteRequest>[]
          : [
              AgentRewriteRequest(
                statement: response,
                status: status,
                facts: [fact],
              ),
            ],
      record: const <String, Object?>{'claims': 1},
    );
  }
}

/// Marks each answer with the number of contradicted sentences given for it.
class _MarksByText implements AgentResponseGatePort {
  _MarksByText(this.marks);
  final Map<String, int> marks;
  var checks = 0;

  @override
  Future<AgentResponseCheck?> check({
    required String agentId,
    required String request,
    required String response,
    String? workspaceId,
  }) async {
    checks++;
    final n = marks[response] ?? 0;
    return AgentResponseCheck(
      text: response,
      rewrite: [
        for (var i = 0; i < n; i++)
          AgentRewriteRequest(statement: 's$i', status: 'conflicting', facts: const ['f']),
      ],
      record: <String, Object?>{'claims': n},
    );
  }
}

class _Gate implements AgentResponseGatePort {
  _Gate({
    this.conflicting = 0,
    this.supported = 0,
    this.speculation = 1,
    this.hedged = 0,
    this.broken = false,
  });
  final int conflicting;
  final int supported;
  final int speculation;

  /// How many of the speculation sentences are hedges (opinion, limit,
  /// offer) rather than unsupported statements of fact.
  final int hedged;
  final bool broken;

  @override
  Future<AgentResponseCheck?> check({
    required String agentId,
    required String request,
    required String response,
    String? workspaceId,
  }) async {
    if (broken) throw StateError('no store');
    return AgentResponseCheck(
      text: response,
      record: <String, Object?>{
        'validationId': 'v1',
        'result': conflicting > 0 ? 'failed' : 'passed',
        'claims': conflicting + supported + speculation,
        'byStatus': <String, Object?>{
          if (conflicting > 0) 'conflicting': conflicting,
          if (supported > 0) 'supported': supported,
          if (speculation > 0) 'speculation': speculation,
        },
        'hedged': hedged,
      },
    );
  }
}

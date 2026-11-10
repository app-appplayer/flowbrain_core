/// TEST-21 — Agent lifecycle facts (timeline auto-recording).
///
/// FR-FBCORE-AGT-080..088. 4 standard fact types:
///   - agent.fork.assigned
///   - agent.fork.evolved
///   - agent.invoked
///   - agent.deleted
///
/// When `recordLifecycleAsFacts=true` (the default), every one of the
/// four lifecycle events above is recorded to the FactGraph using the
/// standard fact schema. Because `entityId == agentId`, a single
/// `FactQuery(entityId: agentId)` returns the agent's lifecycle
/// timeline in chronological order.
library;

import 'package:flowbrain_core/flowbrain_core.dart';
import 'package:flowbrain_core/src/agent/agent_lifecycle_entity.dart';
import 'package:mcp_knowledge/mcp_knowledge.dart' show Entity, FactGraphRuntime;
import 'package:test/test.dart';

/// The entity store of a fact-graph release that exposes it (the runtime's
/// own member wins where there is one).
extension on FactGraphRuntime {
  // ignore: unused_element
  dynamic get entityStorage => (this as dynamic).entityStorage;
}

KnowledgeSystem _buildSystem({
  bool recordLifecycleAsFacts = true,
  bool enableGrowthTracking = true,
  SkillBundleRegistry? skillRegistry,
}) {
  final infra = InfraPorts.inMemory().copyWith(
    llm: StubLlmPort(),
    mcp: const StubMcpPort(),
  );
  final eventBus = KnowledgeEventBus();

  final skillRuntime = skillRegistry == null
      ? null
      : SkillRuntime(
          registry: skillRegistry,
          ports: SkillPorts(llm: StubLlmPort(), mcp: const StubMcpPort()),
        );

  late final KnowledgeSystem system;
  final subsystem = AgentSubsystem.create(
    knowledgeSystemRef: () => system,
    infraPorts: infra,
    eventBus: eventBus,
    config: AgentConfig(
      recordLifecycleAsFacts: recordLifecycleAsFacts,
      enableGrowthTracking: enableGrowthTracking,
    ),
  );
  system = KnowledgeSystem(
    config: KnowledgeConfig.defaults,
    infraPorts: infra,
    skillRuntime: skillRuntime,
    agentRegistry: subsystem.registry,
    agentRuntime: subsystem.runtime,
    eventBus: eventBus,
  );
  return system;
}

SkillBundle _bundle(String id) => SkillBundle(
      schemaVersion: '0.1.0',
      manifest: SkillManifest(
        id: id,
        name: id,
        version: '1.0.0',
        provider: 'test',
      ),
      procedures: const [],
    );

void main() {
  group('Agent lifecycle facts', () {
    test('T-AGT-LF-001 — fork.assigned fact recorded on pool fork',
        () async {
      final skillReg = MemorySkillRegistry();
      await skillReg.registerSkill(_bundle('content_translate'));
      final system = _buildSystem(skillRegistry: skillReg);
      await system.agents.createAgent(
        id: 'editor',
        displayName: 'Editor',
        model: ModelSpec.stub(),
        workspaceId: 'w1',
      );

      await system.agents.assignSkillFromPool('editor', 'content_translate');

      final facts = await system.facts.queryFacts(
        const FactQuery(workspaceId: 'w1', entityId: 'editor'),
      );
      final assigned =
          facts.where((f) => f.type == AgentLifecycleFactType.forkAssigned);
      expect(assigned, hasLength(1));
      final fact = assigned.first;
      expect(fact.entityId, equals('editor'));
      expect(fact.content['source'], equals('pool:content_translate'));
      expect(
        fact.content['forkedRef'],
        equals('editor::content_translate'),
      );
      expect(
        fact.content['lineage'],
        equals(const ['pool:content_translate']),
      );
    });

    test('T-AGT-LF-002 — transfer fact carries chained lineage', () async {
      final skillReg = MemorySkillRegistry();
      await skillReg.registerSkill(_bundle('content_translate'));
      final system = _buildSystem(skillRegistry: skillReg);
      for (final id in ['editor', 'publisher']) {
        await system.agents.createAgent(
          id: id,
          displayName: id,
          model: ModelSpec.stub(),
          workspaceId: 'w1',
        );
      }
      await system.agents.assignSkillFromPool('editor', 'content_translate');
      await system.agents.assignSkill(
        'publisher',
        const AgentForkSource(
          agentId: 'editor',
          axis: AgentAxis.skill,
          forkedRef: 'editor::content_translate',
        ),
      );

      final facts = await system.facts.queryFacts(
        const FactQuery(workspaceId: 'w1', entityId: 'publisher'),
      );
      final transferFact =
          facts.singleWhere((f) => f.type == AgentLifecycleFactType.forkAssigned);
      expect(
        transferFact.content['source'],
        equals('agent:editor/skill/editor::content_translate'),
      );
      expect(
        transferFact.content['lineage'],
        equals(const [
          'pool:content_translate',
          'agent:editor/skill/editor::content_translate',
        ]),
      );
      expect(
        transferFact.content['forkedRef'],
        equals('publisher::editor::content_translate'),
      );
    });

    test('T-AGT-LF-003 — agent.invoked fact recorded on ask', () async {
      final system = _buildSystem();
      await system.agents.createAgent(
        id: 'editor',
        displayName: 'Editor',
        model: ModelSpec.stub(),
        workspaceId: 'w1',
      );

      await system.agents.ask('editor', 'hello');

      final facts = await system.facts.queryFacts(
        const FactQuery(workspaceId: 'w1', entityId: 'editor'),
      );
      final invoked =
          facts.where((f) => f.type == AgentLifecycleFactType.agentInvoked);
      expect(invoked, hasLength(1));
      expect(invoked.first.content['turnIndex'], equals(0));
      expect(invoked.first.content['success'], isTrue);
    });

    test('T-AGT-LF-005 — fork.evolved fact recorded on recordEvolution',
        () async {
      final system = _buildSystem();
      await system.agents.createAgent(
        id: 'editor',
        displayName: 'Editor',
        model: ModelSpec.stub(),
        workspaceId: 'w1',
      );
      await system.agentRegistry!.recordEvolution(
        agentId: 'editor',
        axis: AgentAxis.skill,
        forkedRef: 'editor::X',
        kind: GrowthKind.variation,
      );

      final facts = await system.facts.queryFacts(
        const FactQuery(
          workspaceId: 'w1',
          entityId: 'editor',
          types: [AgentLifecycleFactType.forkEvolved],
        ),
      );
      expect(facts, hasLength(1));
      expect(facts.first.content['axis'], equals('skill'));
      expect(facts.first.content['kind'], equals('variation'));
    });

    test('T-AGT-LF-006 — facts are recorded even when growthTracking is off', () async {
      final system = _buildSystem(enableGrowthTracking: false);
      await system.agents.createAgent(
        id: 'editor',
        displayName: 'Editor',
        model: ModelSpec.stub(),
        workspaceId: 'w1',
      );
      final emitted = <AgentForkEvolvedEvent>[];
      system.eventBus.on<AgentForkEvolvedEvent>().listen(emitted.add);

      await system.agentRegistry!.recordEvolution(
        agentId: 'editor',
        axis: AgentAxis.skill,
        forkedRef: 'editor::X',
        kind: GrowthKind.variation,
      );
      await Future<void>.delayed(Duration.zero);

      // Event suppressed (growthTracking false), but fact is still recorded
      // because the timeline is observability — orthogonal to growth events.
      expect(emitted, isEmpty);
      final facts = await system.facts.queryFacts(
        const FactQuery(
          workspaceId: 'w1',
          entityId: 'editor',
          types: [AgentLifecycleFactType.forkEvolved],
        ),
      );
      expect(facts, hasLength(1));
    });

    test('T-AGT-LF-007 — agent.deleted fact recorded on delete', () async {
      final system = _buildSystem();
      await system.agents.createAgent(
        id: 'editor',
        displayName: 'Editor',
        model: ModelSpec.stub(),
        workspaceId: 'w1',
      );

      await system.agents.deleteAgent('editor');

      final facts = await system.facts.queryFacts(
        const FactQuery(
          workspaceId: 'w1',
          entityId: 'editor',
          types: [AgentLifecycleFactType.agentDeleted],
        ),
      );
      expect(facts, hasLength(1));
    });

    test('T-AGT-LF-008 — recordLifecycleAsFacts=false → no facts written',
        () async {
      final system = _buildSystem(recordLifecycleAsFacts: false);
      await system.agents.createAgent(
        id: 'editor',
        displayName: 'Editor',
        model: ModelSpec.stub(),
        workspaceId: 'w1',
      );
      await system.agents.ask('editor', 'hi');
      await system.agentRegistry!.recordEvolution(
        agentId: 'editor',
        axis: AgentAxis.skill,
        forkedRef: 'editor::X',
        kind: GrowthKind.variation,
      );

      final facts = await system.facts.queryFacts(
        const FactQuery(workspaceId: 'w1', entityId: 'editor'),
      );
      // No `agent.*` facts should be present.
      expect(
        facts.where((f) => f.type.startsWith('agent.')),
        isEmpty,
      );
    });

    test('T-AGT-LF-011 — entityId timeline returns multi-event chronology',
        () async {
      final skillReg = MemorySkillRegistry();
      await skillReg.registerSkill(_bundle('X'));
      final system = _buildSystem(skillRegistry: skillReg);
      await system.agents.createAgent(
        id: 'editor',
        displayName: 'Editor',
        model: ModelSpec.stub(),
        workspaceId: 'w1',
      );

      await system.agents.assignSkillFromPool('editor', 'X');
      await system.agents.ask('editor', 'hi');
      await system.agentRegistry!.recordEvolution(
        agentId: 'editor',
        axis: AgentAxis.skill,
        forkedRef: 'editor::X',
        kind: GrowthKind.variation,
      );

      final facts = await system.facts.queryFacts(
        const FactQuery(workspaceId: 'w1', entityId: 'editor'),
      );
      final agentFacts =
          facts.where((f) => f.type.startsWith('agent.')).toList();
      expect(agentFacts.length, greaterThanOrEqualTo(3));
      // All three lifecycle types present.
      final types = agentFacts.map((f) => f.type).toSet();
      expect(types, contains(AgentLifecycleFactType.forkAssigned));
      expect(types, contains(AgentLifecycleFactType.agentInvoked));
      expect(types, contains(AgentLifecycleFactType.forkEvolved));
    });

    test('T-AGT-LF-012 — the entity a lifecycle fact refers to exists once',
        () async {
      final system = _buildSystem();
      await system.agents.createAgent(
        id: 'editor',
        displayName: 'Editor',
        model: ModelSpec.stub(),
        workspaceId: 'w1',
      );
      await system.agents.ask('editor', 'hi');
      await system.agents.ask('editor', 'again');
      await system.agents.deleteAgent('editor');

      final entity = await system.factGraph.entityStorage.getEntity('editor');
      expect(entity, isNotNull);
      expect(entity!.type, 'agent');
      expect(entity.workspaceId, 'w1');
      final facts = await system.facts.queryFacts(
        const FactQuery(workspaceId: 'w1', entityId: 'editor'),
      );
      expect(
        facts.map((f) => f.type),
        contains(AgentLifecycleFactType.agentDeleted),
      );
    });

    test('T-AGT-LF-013 — an entity that is already there is left as it is',
        () async {
      final system = _buildSystem();
      final at = DateTime.utc(2026, 1, 1);
      await system.factGraph.entityStorage.saveEntity(
        Entity(
          entityId: 'editor',
          workspaceId: 'w1',
          type: 'person',
          canonicalName: 'The Editor',
          createdAt: at,
          updatedAt: at,
        ),
      );
      await system.agents.createAgent(
        id: 'editor',
        displayName: 'Editor',
        model: ModelSpec.stub(),
        workspaceId: 'w1',
      );
      await system.agents.ask('editor', 'hi');

      final entity = await system.factGraph.entityStorage.getEntity('editor');
      expect(entity!.type, 'person');
      expect(entity.canonicalName, 'The Editor');
      expect(entity.updatedAt, at);
    });

    test('T-AGT-LF-014 — each agent gets its own entity, in its workspace',
        () async {
      final system = _buildSystem();
      for (final (id, ws) in [('a1', 'w1'), ('a2', 'w2')]) {
        await system.agents.createAgent(
          id: id,
          displayName: id,
          model: ModelSpec.stub(),
          workspaceId: ws,
        );
        await system.agents.ask(id, 'hi');
      }
      final a1 = await system.factGraph.entityStorage.getEntity('a1');
      final a2 = await system.factGraph.entityStorage.getEntity('a2');
      expect(a1!.workspaceId, 'w1');
      expect(a2!.workspaceId, 'w2');
      expect(a1.canonicalName, 'a1');
      expect(a1.type, 'agent');
    });

    test('T-AGT-LF-015 — a fact that names no entity registers none',
        () async {
      final system = _buildSystem();
      await ensureAgentEntity(
        system,
        FactRecord(
          id: 'x/1',
          workspaceId: 'w1',
          type: 'note',
          content: const {},
          createdAt: DateTime.utc(2026, 1, 1),
        ),
      );
      final found = await system.factGraph.entityStorage
          .getEntity('x/1');
      expect(found, isNull);
    });

    test('T-AGT-LF-016 — with lifecycle facts off no entity is registered',
        () async {
      final system = _buildSystem(recordLifecycleAsFacts: false);
      await system.agents.createAgent(
        id: 'editor',
        displayName: 'Editor',
        model: ModelSpec.stub(),
        workspaceId: 'w1',
      );
      await system.agents.ask('editor', 'hi');
      expect(await system.factGraph.entityStorage.getEntity('editor'), isNull);
    });
  });
}

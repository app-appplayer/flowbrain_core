/// FlowBrain Core — the graph entity an agent lifecycle fact refers to.
///
/// A lifecycle fact names its agent as the fact's entity, and the graph's
/// integrity check (FT-2) requires every referenced entity to exist. The
/// fact store does not create entities as a side effect of a write, so the
/// agent subsystem registers the agent once, under the agent's own id, before
/// the first fact that refers to it.
library;

import 'package:mcp_bundle/mcp_bundle.dart' as mb;
import 'package:mcp_knowledge/mcp_knowledge.dart' as kn;

import '../system/knowledge_system.dart';

/// The entity type an agent is registered under.
const String agentEntityType = 'agent';

/// Registers the entity [fact] refers to when the graph does not have it yet.
/// An entity that exists is left as it is; a fact without an entity needs
/// nothing.
Future<void> ensureAgentEntity(KnowledgeSystem system, mb.FactRecord fact) async {
  final id = fact.entityId;
  if (id == null) return;
  // The entity store is reached through the runtime; a fact-graph release
  // that does not expose it has nothing for the agent to register in, and the
  // fact is written as before.
  final dynamic storage;
  try {
    storage = (system.factGraph as dynamic).entityStorage;
  } on NoSuchMethodError {
    return;
  }
  if (await storage.getEntity(id) != null) return;
  final at = fact.createdAt;
  await storage.saveEntity(
    kn.Entity(
      entityId: id,
      workspaceId: fact.workspaceId,
      type: agentEntityType,
      canonicalName: id,
      createdAt: at,
      updatedAt: at,
    ),
  );
}

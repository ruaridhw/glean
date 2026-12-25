library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:glean/api/models/recipes.dart';
import 'package:glean/data/models/recipe_view.dart';
import 'package:glean/data/providers/database_providers.dart';
import 'package:glean/data/providers/recipe_proposal.dart';
import 'package:glean/data/providers/repository_providers.dart';
import 'package:glean/design_system/design_system.dart';
import 'package:glean/router/app_routes.dart';
import 'package:go_router/go_router.dart';

import 'recipe_preview_screen.dart';

Future<int> saveApiRecipe(WidgetRef ref, RecipeOut detail) =>
    saveRecipeProposal(
      ref.read(recipesRepositoryProvider),
      ref.read(currentUserIdProvider),
      detail,
    );

/// Returns false on failure so the detail screen does not navigate away.
Future<bool> deleteRecipeWithUndo(
  BuildContext context,
  WidgetRef ref,
  RecipeView recipe,
) {
  final repository = ref.read(recipesRepositoryProvider);
  final userId = ref.read(currentUserIdProvider);
  return GleanSnackBar.runUndoable(
    context,
    perform: () => repository.deleteWithSnapshot(id: recipe.id, userId: userId),
    undo: (snapshot) =>
        repository.restoreDeleted(snapshot: snapshot, userId: userId),
    message: '${recipe.title} removed',
    failureMessage: 'Could not remove ${recipe.title}. Try again.',
    undoFailureMessage: 'Could not restore ${recipe.title}.',
  );
}

/// Preview, don't save. A result already in the user's library (matched by `external_id`) goes straight to the
/// saved detail, with a snackbar saying so, rather than a redundant "unsaved" preview.
Future<void> openRecipeResult(
  BuildContext context,
  WidgetRef ref,
  RecipeSearchResult result,
) async {
  ref.read(hapticsProvider).lightImpact();
  final existing = await ref
      .read(recipesRepositoryProvider)
      .getByExternalId(
        externalId: result.externalId,
        userId: ref.read(currentUserIdProvider),
      );
  if (!context.mounted) return;

  if (existing != null) {
    GleanSnackBar.show(context, 'Already saved');
    unawaited(
      context.pushNamed(
        AppRoutes.mealsDetail.name,
        pathParameters: <String, String>{'id': '${existing.id}'},
      ),
    );
    return;
  }

  unawaited(
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => RecipePreviewScreen(externalId: result.externalId),
      ),
    ),
  );
}

/// What the phone says about the household to the backend. Generate and Discover both send these, so a recipe
/// one of them would refuse is refused by the other.
library;

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:glean/api/models/meal_plan.dart';
import 'package:glean/data/models/household_profile.dart';
import 'package:glean/data/models/meal_plan_entry_view.dart';
import 'package:glean/data/providers/repository_providers.dart';
import 'package:glean/logging/logging.dart';

/// The profile to send. One that cannot be read is logged and left out, so a damaged row costs the profile,
/// not the request.
Future<HouseholdProfile?> readHouseholdProfile(Ref ref, String userId) async {
  try {
    return await ref.read(householdProfileRepositoryProvider).get(userId);
  } catch (error) {
    unawaited(
      ref
          .read(gleanLoggerProvider)
          ?.error(
            'household profile unreadable; continuing without it: ${describeError(error)}',
          ),
    );
    return null;
  }
}

/// [cooked] (see `PlanRepository.plannerHistory`) as the wire carries it.
List<CookedHistoryItem> cookedHistoryItems(List<MealPlanEntryView> cooked) => [
  for (final entry in cooked)
    CookedHistoryItem(
      recipeId: entry.externalIdSnapshot,
      title: entry.recipeTitle,
      // UTC, with the offset the wire format needs: a local wall clock read as UTC aged a
      // 41d23h-old cook past the six-week floor in a UTC-7 zone.
      cookedAt: entry.cookedAt!.toUtc(),
      // The latest thumb and its note, if any; the backend keeps a thumbs-down recipe out and reads
      // nothing else from either.
      rating: entry.rating?.dbValue,
      note: entry.note,
    ),
];

import 'package:flutter/material.dart';

/// What the app is currently doing.
///
/// Deliberately only three. Every extra mode is another thing a blind user
/// has to track without being able to glance at the screen, and the whole
/// design principle here is that the *default* mode already does almost
/// everything automatically — currency and sign reading need no mode switch
/// at all. Document is separate only because it must suppress navigation
/// chatter to coach framing, and Explore only because scene description is
/// on-demand by nature.
enum AppMode {
  navigate(
    label: 'Navigate',
    icon: Icons.directions_walk,
    announcement: 'Navigation mode. Obstacles, money and signs are automatic.',
    description: 'Obstacles, currency and signs — all automatic',
  ),

  document(
    label: 'Read document',
    icon: Icons.menu_book,
    announcement: 'Document mode. Hold the page in front of the camera and '
        'I will guide you.',
    description: 'Guided page framing, then reads the whole page',
  ),

  explore(
    label: 'Explore',
    icon: Icons.travel_explore,
    announcement: 'Explore mode. Tap anywhere to describe what is in front '
        'of you.',
    description: 'Tap to describe the scene on demand',
  );

  const AppMode({
    required this.label,
    required this.icon,
    required this.announcement,
    required this.description,
  });

  final String label;
  final IconData icon;

  /// Spoken when entering the mode. A blind user gets no visual confirmation
  /// that the switch happened, so the app must say so.
  final String announcement;

  final String description;

  /// Navigation guidance runs only where it is useful. In document mode it
  /// would talk over the framing coaching; in explore mode the user is
  /// standing still and asking questions.
  bool get runsNavigation => this == AppMode.navigate;

  /// Currency runs automatically wherever the user might plausibly be handed
  /// money — which is not while reading a page.
  bool get runsCurrency => this == AppMode.navigate || this == AppMode.explore;

  /// Always-on sign reading only makes sense while moving around.
  bool get runsInstantOcr => this == AppMode.navigate;

  AppMode get next => AppMode.values[(index + 1) % AppMode.values.length];
}

/*
 * radio_templates -- what somebody may want of a radio, ready to be chosen.
 *
 * Frequencies, protocols and what comes first are for people who know radio. Everybody
 * else says what they want to receive, and the rest follows (owner, 2 January 2027). A
 * template is nothing of its own: it sets what can also be set by hand, and holds as
 * long as the radio is set that way.
 */
import 'radio_languages.dart';

class RadioTemplate {
  const RadioTemplate(this.id, this.name, this.about, this.icon, this.parts);

  final String id, name, about, icon;

  /// A protocol, on the frequency it is usual on where this device is, or on the one
  /// that is named; `first`: when a satellite passes there, the others wait.
  final List<({String language, int hz, bool first})> parts;

  /// Its frequencies for somebody whose clock is [hours] from UTC.
  List<({String language, int hz, bool first})> at(int hours) => [
        for (final p in parts)
          (
            language: p.language,
            hz: p.hz != 0 ? p.hz : radioUsual(kRadioLanguages.firstWhere((d) => d.id == p.language), hours)!.hz,
            first: p.first,
          ),
      ];
}

const List<RadioTemplate> kRadioTemplates = [
  RadioTemplate('amateurs', 'Messages of radio amateurs', 'Short messages, positions and weather stations around you',
      'chat', [(language: 'aprs', hz: 0, first: false)]),
  RadioTemplate('weather', 'Weather pictures', 'Clouds, land and sea from satellites. Needs an antenna outside', 'image',
      [(language: 'weather', hz: 0, first: false)]),
  RadioTemplate('both', 'Messages and weather pictures', 'Messages all day, and the picture when a satellite passes',
      'satellite', [(language: 'aprs', hz: 0, first: false), (language: 'weather', hz: 0, first: true)]),
  RadioTemplate('space', 'Messages over the space station', 'For some minutes, each time it passes', 'public',
      [(language: 'aprs', hz: 145825000, first: false)]),
  RadioTemplate('pagers', 'Pager messages', 'Messages and news sent to pagers in Europe', 'notifications',
      [(language: 'pagers', hz: 0, first: false)]),
];

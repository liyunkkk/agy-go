import 'package:material_ui/material_ui.dart';

import '../../l10n/app_strings.dart';
import '../theme/app_icons.dart';

/// Top-level pages reachable from SessionsDrawer, QuickPanel, and AllFeaturesPage.
enum DrawerDestination {
  engine,
  workspaces,
  files,
  remote,
  terminal,
  schedules,
  heatmap,
  phone,
  pet,
  share,
  keepAlive,
  features,
  settings,
  settingsSearch;

  IconData get icon => switch (this) {
    DrawerDestination.engine => AppIcons.engine,
    DrawerDestination.workspaces => AppIcons.workspace,
    DrawerDestination.files => AppIcons.files,
    DrawerDestination.remote => AppIcons.remoteHosts,
    DrawerDestination.terminal => AppIcons.terminal,
    DrawerDestination.schedules => AppIcons.scheduled,
    DrawerDestination.heatmap => AppIcons.calendar,
    DrawerDestination.phone => AppIcons.phoneControl,
    DrawerDestination.pet => AppIcons.pet,
    DrawerDestination.share => AppIcons.share,
    DrawerDestination.keepAlive => AppIcons.keepAlive,
    DrawerDestination.features => AppIcons.allFeatures,
    DrawerDestination.settings => AppIcons.settings,
    DrawerDestination.settingsSearch => AppIcons.search,
  };

  String get label => localizedLabel(const AppStrings(isEn: false));

  String localizedLabel(AppStrings s) => switch (this) {
    DrawerDestination.engine => s.localEngine,
    DrawerDestination.workspaces => s.workspaces,
    DrawerDestination.files => s.files,
    DrawerDestination.remote => s.sshHosts,
    DrawerDestination.terminal => s.terminal,
    DrawerDestination.schedules => s.schedules,
    DrawerDestination.heatmap => s.activityHeatmap,
    DrawerDestination.phone => s.phoneControl,
    DrawerDestination.pet => s.pet,
    DrawerDestination.share => s.shareReplay,
    DrawerDestination.keepAlive => s.keepAlive,
    DrawerDestination.features => s.allFeatures,
    DrawerDestination.settings => s.settings,
    DrawerDestination.settingsSearch => s.searchSettings,
  };
}

import 'package:flutter/material.dart';
import 'package:get/get.dart';

class HomeController extends GetxController {
  final currentTab = 0.obs;

  /// Built the first time the Agent tab is opened, so unkernel does not
  /// boot with the rest of the app.
  final agentReady = false.obs;

  /// Built the first time the Apps tab is opened, so no WebView is created
  /// at startup.
  final appsReady = false.obs;

  // Tab order: Chat, Models, Server, Settings, Apps, Agent (Agent only where
  // the shell or the WebView exists).
  static const appsTab = 4;
  static const agentTab = 5;

  /// Root scaffold key — the chat sidebar hangs off the root so it slides
  /// over the bottom navigation bar instead of under it.
  final scaffoldKey = GlobalKey<ScaffoldState>();

  void changeTab(int index) {
    if (index == agentTab) agentReady.value = true;
    if (index == appsTab) appsReady.value = true;
    currentTab.value = index;
  }

  void openSidebar() => scaffoldKey.currentState?.openDrawer();

  void closeSidebar() => scaffoldKey.currentState?.closeDrawer();
}

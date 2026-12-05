#!/bin/sh
set -eu

Domain=com.superlogical.rex

defaults write "$Domain" Workspace.activityGrouping -string priority
defaults write "$Domain" Workspace.activityGroupingResetToPriority -bool true
defaults write "$Domain" Workspace.cursorShader -string warp
defaults write "$Domain" Workspace.cursorShadersEnabled -bool false
defaults write "$Domain" Workspace.darkThemeID -string merino-dark
defaults write "$Domain" Workspace.experiments.isAdvancedAppearanceEnabled -bool true
defaults write "$Domain" Workspace.inactivePaneFadeMode -string both
defaults write "$Domain" Workspace.interfaceStyle -string useTheme
defaults write "$Domain" Workspace.lightThemeID -string merino-light
defaults write "$Domain" Workspace.paneDensity -string compact
defaults write "$Domain" Workspace.sidebarCollapsed -bool true
defaults write "$Domain" Workspace.sidebarPosition -string left
defaults write "$Domain" Workspace.sidebarShowsActivity -bool false
defaults write "$Domain" Workspace.tabBarEdge -string top
defaults write "$Domain" Workspace.tabIconTintMode -string off
defaults write "$Domain" Workspace.tabStyle -string vertical
defaults write "$Domain" Workspace.terminalCellHeightPercent -float 0
defaults write "$Domain" Workspace.terminalCursorStyle -string underline
defaults write "$Domain" Workspace.terminalFontName -string 'JetBrains Mono'
defaults write "$Domain" Workspace.terminalFontPointSize -float 28
defaults write "$Domain" Workspace.terminalFontSmoothing -bool true
defaults write "$Domain" Workspace.terminalFontStyle -string Thin
defaults write "$Domain" Workspace.terminalImproveTextContrast -bool true
defaults write "$Domain" Workspace.terminalSmoothScrolling -bool true
defaults write "$Domain" Workspace.terminalUseThemePalette -bool false
defaults write "$Domain" Workspace.terminalUsesBoldFace -bool false
defaults write "$Domain" Workspace.terminalUsesDisplayP3 -bool false
defaults write "$Domain" Workspace.terminalUsesItalicFace -bool false
defaults write "$Domain" Workspace.toolbarBehavior -string alwaysShow
defaults write "$Domain" Workspace.usesAdvancedCustomization -bool true
defaults write "$Domain" Workspace.usesInactiveWindowStyles -bool false
defaults write "$Domain" Workspace.usesPaneGlass -bool true
defaults write "$Domain" Workspace.usesStandardInactiveWindowPaneStyles -bool true
defaults write "$Domain" Workspace.windowBlurPercent -int 0
defaults write "$Domain" Workspace.windowSaturationPercent -int 0
defaults write "$Domain" Workspace.windowTransparencyPercent -int 50

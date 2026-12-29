---
name: Vokel (Acadie Intelligent Inc.)
description: Native iOS and iPadOS design system for Vokel, aligned with Acadie Intelligent Brand Kit V2 ("Nœud tressé"): imperative Dark Ink (#0A0F14) signature surface, optional Light Cream (#E8E4DB), dual Amber/Teal accents with zero Amber-to-Teal gradients, and research-instrument tabular monospaced metrics.
typography:
  large-title: { fontSize: 34px, lineHeight: 41px, fontWeight: 600 }
  title-2: { fontSize: 22px, lineHeight: 28px, fontWeight: 600 }
  headline: { fontSize: 17px, lineHeight: 22px, fontWeight: 600 }
  body: { fontSize: 17px, lineHeight: 22px, fontWeight: 400 }
  subhead: { fontSize: 15px, lineHeight: 20px, fontWeight: 400 }
  footnote: { fontSize: 13px, lineHeight: 18px, fontWeight: 400 }
  caption-1: { fontSize: 12px, lineHeight: 16px, fontWeight: 500 }
colors:
  bg-dark: "#0A0F14"
  surface-dark: "#0F1419"
  surface-secondary-dark: "#151C24"
  border-dark: "#1E2A36"
  ink-primary-dark: "#E8E8E8"
  ink-secondary-dark: "#8899AA"
  accent-amber-dark: "#D4A853"
  accent-on-solid-dark: "#0A0F14"
  accent-teal-dark: "#3B82C4"
  recording-dark: "#DC2626"
  recording-text-dark: "#EF4444"
  success-dark: "#4ADE80"
  warning-dark: "#FBBF24"
  bg-light: "#E8E4DB"
  surface-light: "#FAF8F4"
  surface-secondary-light: "#F2EFE8"
  border-light: "#D1CBC0"
  ink-primary-light: "#1A1A1A"
  ink-secondary-light: "#595959"
  accent-amber-light: "#8A681B"
  accent-on-solid-light: "#FFFFFF"
  accent-teal-light: "#2B6FA0"
  recording-light: "#9E2A2A"
  recording-on-solid: "#FFFFFF"
  success-light: "#15803D"
spacing:
  "50": 4px
  "100": 8px
  "150": 12px
  "200": 16px
  "250": 20px
  "300": 24px
  "400": 32px
rounded:
  small: 6px
  medium: 10px
  large: 14px
  extra-large: 24px
  full: 9999px
targets: { touch: 44, min: 28 }
---

## Overview

- **Product**: Vokel by **Acadie Intelligent Inc.**, a 100% on-device voice dictation, real-time offline translation, and Meeting Mode app with structured local minutes for iPhone and iPad.
- **Brand alignment**: Follows **Acadie Intelligent Brand Kit V2 ("Nœud tressé")** ("A research lab with taste"):
  - **Imperative Dark Ink default (`#0A0F14`)**: Vokel launches in Dark Ink (`#0A0F14` canvas, `#0F1419` cards, `#151C24` secondary wells, `#1E2A36` 1 px borders) by default, with an Appearance switch in Settings for System or Light Cream (`#E8E4DB` / `#FAF8F4` / `#F2EFE8` / `#D1CBC0`).
  - **Strict Two-Pole Accent Discipline (zero gradient between Amber and Teal)**:
    - **Acadie Amber (`#D4A853` dark / `#8A681B` cream)**: primary user actions (Microphone, Copy CTA, Start Meeting, active tab, audio playback, action items, markers). Solid Amber carries `#0A0F14` ink in dark mode (8.73:1 WCAG AAA) and `#FFFFFF` in light mode (5.15:1 WCAG AA).
    - **Acadie Teal (`#3B82C4` dark / `#2B6FA0` cream)**: on-device R&D intelligence signals (real-time translation pane & target border, contextual homophone refinement, meeting icon & AI minutes synthesis, clickable transcript timestamps).
    - **The Red Silence Rule**: red (`#EF4444` / `#DC2626` dark, `#9E2A2A` light) appears exclusively for live recording Stop, real errors, and destructive confirmations.
  - **The Mono Means Measurement Rule**: monospaced tabular digits & labels appear solely for statuses, durations, clocks (`HH:MM:SS`), language pair codes (`FR → ES`), audio positions, and uppercase tracked section eyebrows (`TRANSLATION · ESPAÑOL`).
- **Systems**: `apple-hig` primary (native navigation, Dynamic Type, 44 × 44 pt touch targets, iPad `NavigationSplitView`) with `material-3` spacing scale and Acadie Intelligent V2 color and radius tokens (`6, 10, 14, 24`).
- **Languages**: 6 complete interface localizations (`en`, `fr`, `es`, `de`, `it`, `pt`).

## Action Budgets & Dynamic Type Rules

- History list row: **0 permanent buttons** (pure Acadie Ink/Cream surfaces, no default system black override).
- Dictate action bar: **1 primary Amber CTA + audio play + `⋯` menu**.
- Horizontal text button rows: **2 buttons max**, stacking via `AdaptiveRow` (`ViewThatFits`) whenever Dynamic Type or longer localized copy (e.g. German) requires it.
- All visual tokens live strictly in `DesignTokens.swift`; the corporate mark lives exclusively in `AcadieMarkView.swift` matching `brand-kit/01-mark/mark-color.svg`.

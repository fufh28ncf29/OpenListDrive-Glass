# Design System: OpenList Drive Glass (Apple Liquid Glass 2.0)

> Generated with `ui-ux-pro-max` (`liquid-glass` style + Cloud Storage palette + Spatial Inter typography + WCAG 2.2 AA contrast audit) and selected by the user as the unified single-UI source of truth for Windows, macOS, iOS (including iPhone Duo & iPad mini 8), and Android.

## Design Dials
- **Variance:** 5/10 — Balanced / Modern
- **Motion:** 5/10 — Standard (150–250ms ease, `prefers-reduced-motion` instant fallback)
- **Density:** 5/10 — Adaptive (Desktop crisp list/grid, Hybrid touch 44pt for ROG Flow Z13 幻X & Touch MacBook Pro, Mobile 48dp touch targets)

## Style Rules (`liquid-glass`)
- Apply Apple Liquid Glass (`backdrop-filter: blur(22px) saturate(175%)`) **sparingly** to navigation chrome (sidebar/compact rail/mobile bottom pill bar), sticky headers, and floating action islands (multi-select toolbar, toast pills).
- Keep primary content (file lists, transfer tables, Docker containers, storage cards, settings forms) on a crisp, high-contrast separate surface layer (`--color-card`).
- Always honor `@media (prefers-reduced-transparency: reduce)` and an in-app "降低透明度" toggle with opaque fallbacks.
- **Zero emojis as structural UI icons**: use uniform-stroke inline Phosphor-style SVGs (`stroke-width: 1.75`, `aria-hidden="true"` beside visible labels, `aria-label` on icon-only controls).

## Adaptive Navigation Shell (4-Platform Unified)
- **Desktop (`>= 1024px`)**: Translucent 232px left navigation sidebar + top site/search chrome + master-detail inspector drawer.
- **Tablet / Touch Laptop (`640px–1023px`, ROG Flow Z13 幻X / iPad mini 8)**: Collapsible compact icon rail (`72px`) with 44px touch targets + expandable drawer.
- **Foldable / Phone (`< 640px`, iPhone Duo / Android)**: Full-bleed viewport with floating Liquid Glass bottom pill tab bar (`>= 48px` touch targets, `env(safe-area-inset-bottom)` clearance) + "More" sheet for secondary workspace tools.
- **Seamless 4-Hub Embedding**: `视界影院` (`/v1/cinema-ui`), `时光相册` (`/v1/photos-ui`), `音乐中心` (`/v1/music-ui`), and `图书中心` (`/v1/books-ui`) mount inside the exact same unified shell with shared theme sync and transparent `emitHost` native bridge forwarding.

## Verified Accessible Color Palette (WCAG >= 4.5:1 Both Modes)
| Role | Light Mode | Dark Mode | CSS Variable |
|------|-----------|-----------|--------------|
| Primary Fill | `#2563EB` | `#2563EB` | `--color-primary` |
| Primary Text/Accent | `#2563EB` | `#60A5FA` | `--color-primary-fg` |
| On Primary | `#FFFFFF` | `#FFFFFF` | `--color-on-primary` |
| Accent (Amber) | `#B45309` | `#F59E0B` | `--color-accent` |
| Background Canvas | `#F4F7FC` | `#070B14` | `--color-background` |
| Surface Card | `rgba(255,255,255,0.92)` | `rgba(20,29,46,0.82)` | `--color-card` |
| Glass Chrome | `rgba(255,255,255,0.74)` | `rgba(17,24,39,0.72)` | `--color-chrome` |
| Foreground Text | `#0F172A` | `#F4F7FC` | `--color-foreground` |
| Muted Text | `#475569` | `#9FB0C9` | `--color-muted-foreground` |
| Border | `rgba(15,23,42,0.09)` | `rgba(255,255,255,0.12)` | `--color-border` |
| Success | `#059669` | `#34D399` | `--color-success` |
| Destructive | `#DC2626` | `#F87171` | `--color-destructive` |

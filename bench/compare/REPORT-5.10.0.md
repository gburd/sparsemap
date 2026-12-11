# sparsemap comparison: C sparsemap, Zig sparsemap, zroar, CRoaring

## Machine

```text
date_utc: 2026-12-11T15:05:45Z
cpu_model: Intel(R) Xeon(R) Platinum 8488C
nproc: 96
pinned_cpu: 7
governor: performance
freq_khz_min_max: 800000 2400000
boost_no_turbo: 1
smt: 1
kernel: Linux 6.1 (Amazon Linux 2023)
zig: 0.16.0
cc (zig cc): clang version 21.1.0
gcc: gcc (GCC) 11.5.0 20240719 (Red Hat 11.5.0-5)
python3: Python 3.9.25
sparsemap: 5.10.0 (release tree, ac99f3d)
zroar: 514fa9d
croaring: 5.0.0
zigsm: zig/src/sparsemap.zig
rounds: 4  budget_ms: 300  quick: 0  quick_zig: 0
```

## How to read this

- Times are the median over every round run.  run.sh alternates the order the implementations are timed in (ABBA), so a column that drifts with position shows up as a wide spread.
- **Every ratio is impl time / c-O3native time. Above 1 = slower than c-O3native, below 1 = faster.**
- `spread` is the largest max/min over rounds among the row's implementations: 1.10 means some implementation's round-to-round times varied by 10%.
- n/a: the implementation does not offer the operation; nothing is emulated (zroar has no rank, select or successor).
- Size rows: bytes per member, in memory (malloc_usable_size of every live block) and serialized.  The ratio there is impl bytes / c-O3native bytes, so above 1 = larger.

## census-income

Ratio = impl time / c-O3native time (above 1 = slower).

| op | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 | spread |
|---|---|---|---|---|---|---|---|---|
| build_sorted | 58.5 ns | n/a | 1.12x (65.7 ns) | n/a | 0.04x (2.6 ns) | 0.05x (3.21 ns) | 0.14x (8.26 ns) | 1.04 |
| build_random | 342 ns | n/a | 1.61x (550 ns) | n/a | 0.42x (143 ns) | 0.13x (44.7 ns) | 0.14x (49.5 ns) | 1.03 |
| contains_rand | 329 ns | 0.22x (73.9 ns) | 1.61x (530 ns) | 0.23x (77 ns) | 0.18x (59.9 ns) | 0.06x (18.7 ns) | 0.30x (98.5 ns) | 1.01 |
| contains_hit | 327 ns | 0.23x (74 ns) | 1.61x (528 ns) | 0.24x (77.1 ns) | 0.18x (58.2 ns) | 0.06x (18.4 ns) | 0.30x (98.7 ns) | 1.01 |
| contains_asc | 10.8 ns | 1.80x (19.4 ns) | 1.42x (15.3 ns) | 2.13x (22.9 ns) | 1.13x (12.2 ns) | 0.54x (5.78 ns) | 1.78x (19.2 ns) | 1.01 |
| rank | 12.2 us | 0.02x (208 ns) | 1.09x (13.3 us) | 0.02x (216 ns) | 0.00654x (79.5 ns) | n/a | 0.03x (394 ns) | 1.04 |
| select | 497 ns | 0.24x (117 ns) | 2.84x (1.41 us) | 0.31x (152 ns) | 0.32x (161 ns) | n/a | 0.88x (440 ns) | 1.04 |
| next | 365 ns | 0.88x (320 ns) | 1.75x (639 ns) | 1.00x (364 ns) | 0.16x (59.5 ns) | n/a | 0.39x (143 ns) | 1.01 |
| locator_build | n/a | 27 us | n/a | 29.4 us | n/a | n/a | n/a | 1.02 |
| iterate | 2.24 ns | n/a | 1.08x (2.42 ns) | n/a | 0.60x (1.34 ns) | 0.55x (1.23 ns) | 3.42x (7.66 ns) | 1.01 |
| cardinality | 1.8 ns | n/a | 0.85x (1.54 ns) | n/a | 0.29x (0.524 ns) | 2.71x (4.87 ns) | 37.30x (67.1 ns) | 1.02 |
| union_card | 5.07 us | n/a | 2.16x (11 us) | n/a | 0.81x (4.12 us) | 0.47x (2.37 us) | 0.69x (3.49 us) | 1.01 |
| intersection_card | 5.06 us | n/a | 2.17x (11 us) | n/a | 0.81x (4.12 us) | 0.46x (2.34 us) | 0.67x (3.37 us) | 1.01 |
| difference_card | 5.06 us | n/a | 2.17x (11 us) | n/a | 0.81x (4.12 us) | 0.47x (2.36 us) | 0.68x (3.44 us) | 1.01 |
| union | 68.7 us | n/a | 1.14x (78.3 us) | n/a | 0.35x (24 us) | 0.14x (9.78 us) | 0.13x (9.26 us) | 1.05 |
| intersection | 51.3 us | n/a | 1.10x (56.6 us) | n/a | 0.20x (10.4 us) | 0.10x (4.92 us) | 0.12x (6.4 us) | 1.01 |
| difference | 63.8 us | n/a | 1.15x (73.1 us) | n/a | 0.27x (17.5 us) | 0.16x (10.3 us) | 0.12x (7.81 us) | 1.03 |
| remove | 678 ns | n/a | 1.63x (1.1 us) | n/a | 0.27x (180 ns) | 0.00917x (6.21 ns) | 0.59x (399 ns) | 1.10 |
| serialize | 2.65 us | n/a | 1.21x (3.21 us) | n/a | 0.71x (1.89 us) | 0.38x (1.01 us) | 0.47x (1.24 us) | 1.09 |
| open_contains | 18.6 us | n/a | 1.12x (20.9 us) | n/a | 1.41x (26.3 us) | 0.00374x (69.6 ns) | 0.17x (3.1 us) | 1.02 |

Bytes per member (ratio = impl bytes / c-O3native bytes, above 1 = larger):

| size | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 |
|---|---|---|---|---|---|---|---|
| size_memory | 0.4531 B | 1.07x (0.484 B) | 1.00x (0.4531 B) | 1.07x (0.484 B) | 1.10x (0.4963 B) | 0.77x (0.3485 B) | 0.75x (0.3377 B) |
| size_serialized | 0.4526 B | n/a | 1.00x (0.4526 B) | n/a | 1.00x (0.4526 B) | 0.77x (0.3483 B) | 0.72x (0.3249 B) |

## census1881

Ratio = impl time / c-O3native time (above 1 = slower).

| op | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 | spread |
|---|---|---|---|---|---|---|---|---|
| build_sorted | 89.2 ns | n/a | 1.21x (108 ns) | n/a | 0.09x (8.14 ns) | 0.03x (2.45 ns) | 0.11x (9.98 ns) | 1.03 |
| build_random | 10.6 us | n/a | 1.38x (14.6 us) | n/a | 0.03x (300 ns) | 0.01x (124 ns) | 0.00892x (94.6 ns) | 1.00 |
| contains_rand | 10.6 us | 0.00997x (105 ns) | 1.39x (14.7 us) | 0.01x (109 ns) | 0.00906x (95.7 ns) | 0.0096x (101 ns) | 0.00476x (50.2 ns) | 1.01 |
| contains_hit | 10.4 us | 0.0099x (103 ns) | 1.39x (14.4 us) | 0.01x (106 ns) | 0.00887x (91.9 ns) | 0.00981x (102 ns) | 0.00487x (50.5 ns) | 1.01 |
| contains_asc | 11.4 ns | 2.26x (25.8 ns) | 1.45x (16.5 ns) | 2.73x (31.1 ns) | 1.60x (18.2 ns) | 1.74x (19.8 ns) | 2.56x (29.1 ns) | 1.01 |
| rank | 196 us | 0.00109x (213 ns) | 1.41x (277 us) | 0.00129x (253 ns) | 0.000628x (123 ns) | n/a | 0.00246x (481 ns) | 1.01 |
| select | 12.9 us | 0.01x (172 ns) | 2.92x (37.5 us) | 0.02x (231 ns) | 0.01x (185 ns) | n/a | 0.03x (380 ns) | 1.03 |
| next | 10.7 us | 0.03x (373 ns) | 1.52x (16.2 us) | 0.04x (467 ns) | 0.00972x (104 ns) | n/a | 0.01x (141 ns) | 1.02 |
| locator_build | n/a | 420 us | n/a | 592 us | n/a | n/a | n/a | 1.01 |
| iterate | 13.1 ns | n/a | 1.18x (15.5 ns) | n/a | 0.46x (6.04 ns) | 0.07x (0.855 ns) | 0.35x (4.54 ns) | 1.02 |
| cardinality | 1.79 ns | n/a | 0.86x (1.53 ns) | n/a | 0.29x (0.524 ns) | 4.41x (7.9 ns) | 60.93x (109 ns) | 1.04 |
| union_card | 2.98 us | n/a | 1.20x (3.58 us) | n/a | 0.10x (307 ns) | 0.05x (137 ns) | 0.12x (346 ns) | 1.15 |
| intersection_card | 2.98 us | n/a | 1.20x (3.57 us) | n/a | 0.10x (304 ns) | 0.04x (131 ns) | 0.04x (130 ns) | 1.06 |
| difference_card | 2.99 us | n/a | 1.20x (3.59 us) | n/a | 0.10x (306 ns) | 0.04x (133 ns) | 0.08x (239 ns) | 1.07 |
| union | 98.7 us | n/a | 1.17x (115 us) | n/a | 0.36x (35.9 us) | 0.03x (2.86 us) | 0.05x (5.09 us) | 1.02 |
| intersection | 27.1 us | n/a | 1.03x (28 us) | n/a | 0.01x (351 ns) | 0.00855x (231 ns) | 0.00824x (223 ns) | 1.04 |
| difference | 90.4 us | n/a | 1.10x (99.6 us) | n/a | 0.20x (18.2 us) | 0.01x (1.17 us) | 0.03x (2.77 us) | 1.01 |
| remove | 18.9 us | n/a | 1.39x (26.3 us) | n/a | 0.01x (237 ns) | 0.00651x (123 ns) | 0.00654x (124 ns) | 1.00 |
| serialize | 6.24 us | n/a | 1.17x (7.27 us) | n/a | 0.53x (3.34 us) | 0.14x (873 ns) | 0.19x (1.22 us) | 1.07 |
| open_contains | 36.8 us | n/a | 1.13x (41.5 us) | n/a | 1.41x (52.1 us) | 0.000941x (34.7 ns) | 0.06x (2.05 us) | 1.03 |

Bytes per member (ratio = impl bytes / c-O3native bytes, above 1 = larger):

| size | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 |
|---|---|---|---|---|---|---|---|
| size_memory | 4.704 B | 1.07x (5.05 B) | 1.00x (4.704 B) | 1.07x (5.05 B) | 1.10x (5.182 B) | 0.43x (2.041 B) | 0.44x (2.075 B) |
| size_serialized | 4.7 B | n/a | 1.00x (4.7 B) | n/a | 1.00x (4.7 B) | 0.43x (2.04 B) | 0.40x (1.887 B) |

## census1881_srt

Ratio = impl time / c-O3native time (above 1 = slower).

| op | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 | spread |
|---|---|---|---|---|---|---|---|---|
| build_sorted | 46 ns | n/a | 1.03x (47.4 ns) | n/a | 0.07x (3.43 ns) | 0.07x (3.45 ns) | 0.25x (11.3 ns) | 1.02 |
| build_random | 198 ns | n/a | 1.57x (310 ns) | n/a | 0.57x (112 ns) | 0.22x (44.5 ns) | 0.22x (43.5 ns) | 1.02 |
| contains_rand | 12.5 ns | 1.08x (13.5 ns) | 1.22x (15.3 ns) | 1.08x (13.6 ns) | 0.49x (6.1 ns) | 0.96x (12.1 ns) | 1.20x (15.1 ns) | 1.01 |
| contains_hit | 9.84 ns | 1.09x (10.8 ns) | 1.29x (12.7 ns) | 1.16x (11.5 ns) | 0.33x (3.28 ns) | 1.59x (15.7 ns) | 2.51x (24.7 ns) | 1.01 |
| contains_asc | 9.26 ns | 1.00x (9.25 ns) | 1.17x (10.9 ns) | 1.02x (9.46 ns) | 0.35x (3.26 ns) | 0.78x (7.24 ns) | 1.64x (15.2 ns) | 1.14 |
| rank | 96 ns | 0.19x (18.3 ns) | 0.90x (86 ns) | 0.21x (20.4 ns) | 0.07x (6.88 ns) | n/a | 0.53x (50.8 ns) | 1.14 |
| select | 15.3 ns | 0.95x (14.5 ns) | 1.46x (22.3 ns) | 1.02x (15.5 ns) | 0.52x (7.96 ns) | n/a | 2.79x (42.6 ns) | 1.02 |
| next | 14.8 ns | 1.42x (21.1 ns) | 1.35x (20 ns) | 1.60x (23.7 ns) | 0.54x (8.07 ns) | n/a | 4.39x (65.2 ns) | 1.11 |
| locator_build | n/a | 237 ns | n/a | 218 ns | n/a | n/a | n/a | 1.03 |
| iterate | 2.35 ns | n/a | 1.13x (2.66 ns) | n/a | 0.74x (1.74 ns) | 0.38x (0.895 ns) | 2.58x (6.07 ns) | 1.02 |
| cardinality | 1.79 ns | n/a | 0.84x (1.5 ns) | n/a | 0.29x (0.524 ns) | 6.11x (10.9 ns) | 141x (252 ns) | 1.02 |
| union_card | 338 ns | n/a | 1.49x (503 ns) | n/a | 0.30x (102 ns) | 0.20x (66.8 ns) | 2.06x (697 ns) | 1.10 |
| intersection_card | 339 ns | n/a | 1.49x (504 ns) | n/a | 0.30x (101 ns) | 0.18x (60.5 ns) | 0.47x (159 ns) | 1.11 |
| difference_card | 338 ns | n/a | 1.50x (505 ns) | n/a | 0.30x (102 ns) | 0.18x (59.9 ns) | 1.24x (419 ns) | 1.09 |
| union | 12.7 us | n/a | 1.07x (13.5 us) | n/a | 0.35x (4.48 us) | 0.14x (1.78 us) | 0.52x (6.6 us) | 1.04 |
| intersection | 2.31 us | n/a | 1.08x (2.49 us) | n/a | 0.06x (139 ns) | 0.07x (153 ns) | 0.14x (329 ns) | 1.04 |
| difference | 14.5 us | n/a | 1.05x (15.2 us) | n/a | 0.16x (2.31 us) | 0.02x (241 ns) | 0.25x (3.62 us) | 1.15 |
| remove | 360 ns | n/a | 1.60x (575 ns) | n/a | 0.37x (134 ns) | 0.02x (5.76 ns) | 0.63x (228 ns) | 1.03 |
| serialize | 594 ns | n/a | 1.39x (824 ns) | n/a | 0.37x (218 ns) | 0.26x (152 ns) | 1.26x (747 ns) | 1.87 |
| open_contains | 4.34 us | n/a | 1.17x (5.1 us) | n/a | 1.58x (6.88 us) | 0.0093x (40.4 ns) | 0.55x (2.38 us) | 1.15 |

Bytes per member (ratio = impl bytes / c-O3native bytes, above 1 = larger):

| size | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 |
|---|---|---|---|---|---|---|---|
| size_memory | 0.5209 B | 1.31x (0.6821 B) | 1.00x (0.5209 B) | 1.31x (0.682 B) | 1.30x (0.6751 B) | 1.66x (0.8625 B) | 1.49x (0.7752 B) |
| size_serialized | 0.5147 B | n/a | 1.00x (0.5147 B) | n/a | 1.00x (0.5142 B) | 1.67x (0.8604 B) | 0.53x (0.2738 B) |

## clustered-u100000000-d0.001

Ratio = impl time / c-O3native time (above 1 = slower).

| op | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 | spread |
|---|---|---|---|---|---|---|---|---|
| build_sorted | 64.6 ns | n/a | 1.16x (74.7 ns) | n/a | 0.04x (2.76 ns) | 0.04x (2.65 ns) | 0.26x (16.5 ns) | 1.05 |
| build_random | 2.72 us | n/a | 1.67x (4.55 us) | n/a | 0.08x (209 ns) | 0.06x (165 ns) | 0.04x (111 ns) | 1.00 |
| contains_rand | 2.74 us | 0.03x (85.2 ns) | 1.67x (4.58 us) | 0.03x (83.2 ns) | 0.03x (72.5 ns) | 0.03x (82.8 ns) | 0.04x (121 ns) | 1.01 |
| contains_hit | 2.79 us | 0.03x (89.5 ns) | 1.67x (4.65 us) | 0.03x (91 ns) | 0.03x (75.7 ns) | 0.04x (118 ns) | 0.07x (188 ns) | 1.01 |
| contains_asc | 11.1 ns | 1.93x (21.4 ns) | 1.39x (15.5 ns) | 2.11x (23.4 ns) | 1.39x (15.4 ns) | 1.30x (14.4 ns) | 6.84x (75.9 ns) | 1.01 |
| rank | 46 us | 0.00415x (191 ns) | 1.08x (49.9 us) | 0.00417x (192 ns) | 0.00153x (70.2 ns) | n/a | 0.18x (8.11 us) | 1.01 |
| select | 3.74 us | 0.03x (127 ns) | 2.36x (8.82 us) | 0.04x (167 ns) | 0.04x (166 ns) | n/a | 2.13x (7.95 us) | 1.01 |
| next | 2.81 us | 0.09x (256 ns) | 1.87x (5.25 us) | 0.09x (262 ns) | 0.03x (73.7 ns) | n/a | 0.07x (201 ns) | 1.01 |
| locator_build | n/a | 98.3 us | n/a | 106 us | n/a | n/a | n/a | 1.02 |
| iterate | 2.1 ns | n/a | 1.06x (2.23 ns) | n/a | 0.59x (1.23 ns) | 0.43x (0.906 ns) | 4.65x (9.76 ns) | 1.01 |
| cardinality | 13.6 ns | n/a | 1.00x (13.6 ns) | n/a | 0.97x (13.1 ns) | 33.88x (461 ns) | 896x (12.2 us) | 1.03 |
| union_card | 29.5 us | n/a | 1.63x (48.2 us) | n/a | 0.99x (29.3 us) | 4.76x (140 us) | 26.00x (767 us) | 1.02 |
| intersection_card | 29.5 us | n/a | 1.63x (48.1 us) | n/a | 0.99x (29.2 us) | 4.73x (140 us) | 23.75x (701 us) | 1.02 |
| difference_card | 29.5 us | n/a | 1.64x (48.4 us) | n/a | 0.98x (29 us) | 4.67x (138 us) | 24.41x (719 us) | 1.02 |
| union | 353 us | n/a | 1.04x (366 us) | n/a | 0.17x (59.2 us) | 2.48x (875 us) | 3.23x (1.14 ms) | 1.02 |
| intersection | 326 us | n/a | 1.15x (376 us) | n/a | 0.18x (59 us) | 1.72x (561 us) | 2.82x (920 us) | 1.01 |
| difference | 328 us | n/a | 1.13x (372 us) | n/a | 0.18x (59.4 us) | 2.22x (728 us) | 2.85x (934 us) | 1.02 |
| remove | 4.75 us | n/a | 1.70x (8.08 us) | n/a | 0.04x (180 ns) | 0.02x (116 ns) | 0.04x (188 ns) | 1.01 |
| serialize | 14.2 us | n/a | 1.46x (20.7 us) | n/a | 0.40x (5.67 us) | 0.92x (13 us) | 2.85x (40.3 us) | 2.22 |
| open_contains | 71.1 us | n/a | 1.31x (93 us) | n/a | 1.25x (88.8 us) | 0.00128x (90.8 ns) | 1.98x (141 us) | 1.04 |

Bytes per member (ratio = impl bytes / c-O3native bytes, above 1 = larger):

| size | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 |
|---|---|---|---|---|---|---|---|
| size_memory | 0.4354 B | 1.19x (0.5175 B) | 1.00x (0.4354 B) | 1.19x (0.5175 B) | 1.30x (0.5645 B) | 4.96x (2.16 B) | 5.09x (2.216 B) |
| size_serialized | 0.4352 B | n/a | 1.00x (0.4352 B) | n/a | 1.00x (0.4352 B) | 4.96x (2.16 B) | 4.20x (1.828 B) |

## clustered-u100000000-d0.01

Ratio = impl time / c-O3native time (above 1 = slower).

| op | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 | spread |
|---|---|---|---|---|---|---|---|---|
| build_sorted | 79.4 ns | n/a | 1.14x (90.2 ns) | n/a | 0.04x (2.79 ns) | 0.03x (2.54 ns) | 0.16x (12.8 ns) | 1.04 |
| build_random | 21.4 us | n/a | 1.62x (34.8 us) | n/a | 0.04x (776 ns) | 0.01x (297 ns) | 0.00515x (110 ns) | 1.03 |
| contains_rand | 31.8 us | 0.00375x (119 ns) | 1.47x (46.8 us) | 0.00399x (127 ns) | 0.00345x (110 ns) | 0.00479x (152 ns) | 0.02x (569 ns) | 1.15 |
| contains_hit | 32.1 us | 0.0037x (119 ns) | 1.47x (47.1 us) | 0.00397x (127 ns) | 0.00339x (109 ns) | 0.00515x (165 ns) | 0.02x (592 ns) | 1.15 |
| contains_asc | 11.5 ns | 2.38x (27.4 ns) | 1.38x (15.9 ns) | 2.57x (29.7 ns) | 1.87x (21.5 ns) | 1.68x (19.4 ns) | 38.34x (442 ns) | 1.08 |
| rank | 465 us | 0.000497x (231 ns) | 1.10x (511 us) | 0.000513x (238 ns) | 0.000242x (113 ns) | n/a | 0.10x (47.8 us) | 1.18 |
| select | 55.7 us | 0.00305x (170 ns) | 1.94x (108 us) | 0.00392x (218 ns) | 0.00375x (209 ns) | n/a | 0.87x (48.3 us) | 1.16 |
| next | 32.2 us | 0.01x (357 ns) | 1.63x (52.5 us) | 0.01x (377 ns) | 0.00356x (114 ns) | n/a | 0.02x (632 ns) | 1.19 |
| locator_build | n/a | 975 us | n/a | 1.06 ms | n/a | n/a | n/a | 1.01 |
| iterate | 2.21 ns | n/a | 1.07x (2.36 ns) | n/a | 0.57x (1.26 ns) | 0.39x (0.852 ns) | 4.28x (9.44 ns) | 1.06 |
| cardinality | 13.6 ns | n/a | 1.00x (13.6 ns) | n/a | 0.97x (13.1 ns) | 87.72x (1.19 us) | 5.13e+03x (69.7 us) | 1.06 |
| union_card | 291 us | n/a | 1.75x (508 us) | n/a | 1.25x (364 us) | 4.82x (1.4 ms) | 24.35x (7.08 ms) | 1.01 |
| intersection_card | 291 us | n/a | 1.74x (507 us) | n/a | 1.24x (363 us) | 4.79x (1.4 ms) | 23.63x (6.89 ms) | 1.01 |
| difference_card | 290 us | n/a | 1.75x (508 us) | n/a | 1.25x (364 us) | 4.81x (1.4 ms) | 23.82x (6.92 ms) | 1.01 |
| union | 3.65 ms | n/a | 1.03x (3.77 ms) | n/a | 0.17x (631 us) | 2.37x (8.65 ms) | 2.66x (9.69 ms) | 1.01 |
| intersection | 3.4 ms | n/a | 1.12x (3.81 ms) | n/a | 0.18x (605 us) | 1.71x (5.8 ms) | 2.34x (7.96 ms) | 1.05 |
| difference | 3.44 ms | n/a | 1.11x (3.83 ms) | n/a | 0.18x (603 us) | 2.24x (7.71 ms) | 2.31x (7.94 ms) | 1.01 |
| remove | 55.6 us | n/a | 1.50x (83.2 us) | n/a | 0.00474x (264 ns) | 0.00341x (190 ns) | 0.00568x (316 ns) | 1.07 |
| serialize | 180 us | n/a | 1.31x (235 us) | n/a | 0.79x (142 us) | 1.06x (190 us) | 1.55x (279 us) | 1.06 |
| open_contains | 980 us | n/a | 1.19x (1.17 ms) | n/a | 1.14x (1.12 ms) | 0.000183x (179 ns) | 0.51x (496 us) | 1.12 |

Bytes per member (ratio = impl bytes / c-O3native bytes, above 1 = larger):

| size | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 |
|---|---|---|---|---|---|---|---|
| size_memory | 0.4225 B | 1.17x (0.496 B) | 1.00x (0.4225 B) | 1.17x (0.496 B) | 1.34x (0.5653 B) | 4.83x (2.04 B) | 4.40x (1.859 B) |
| size_serialized | 0.4225 B | n/a | 1.00x (0.4225 B) | n/a | 1.00x (0.4224 B) | 4.83x (2.04 B) | 4.22x (1.781 B) |

## longruns

Ratio = impl time / c-O3native time (above 1 = slower).

| op | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 | spread |
|---|---|---|---|---|---|---|---|---|
| build_sorted | 2.27e-06 ns | n/a | 1.03x (2.34e-06 ns) | n/a | 0.04x (9.73e-08 ns) | 3.1e+06x (7.05 ns) | 1.34e+03x (0.00305 ns) | 1.02 |
| build_random | 110 us | n/a | 1.62x (177 us) | n/a | 0.30x (32.6 us) | 0.01x (1.37 us) | 0.00196x (215 ns) | 1.06 |
| contains_rand | 7.59 ns | 1.34x (10.2 ns) | 1.18x (8.96 ns) | 1.39x (10.6 ns) | 0.40x (3.06 ns) | 19.46x (148 ns) | 235x (1.78 us) | 1.11 |
| contains_hit | 7.68 ns | 1.33x (10.2 ns) | 1.18x (9.03 ns) | 1.42x (10.9 ns) | 0.38x (2.94 ns) | 18.96x (146 ns) | 232x (1.78 us) | 1.04 |
| contains_asc | 9.44 ns | 1.07x (10.1 ns) | 1.16x (10.9 ns) | 1.13x (10.7 ns) | 0.34x (3.19 ns) | 2.21x (20.9 ns) | 183x (1.73 us) | 1.06 |
| rank | 16.4 ns | 1.02x (16.8 ns) | 1.05x (17.3 ns) | 1.17x (19.3 ns) | 0.24x (3.91 ns) | n/a | 1.53e+04x (252 us) | 1.07 |
| select | 11 ns | 1.27x (14 ns) | 1.04x (11.5 ns) | 1.38x (15.2 ns) | 0.66x (7.23 ns) | n/a | 2.06e+04x (227 us) | 1.02 |
| next | 7.43 ns | 3.07x (22.8 ns) | 1.08x (8.04 ns) | 3.36x (25 ns) | 0.51x (3.81 ns) | n/a | 267x (1.99 us) | 1.02 |
| locator_build | n/a | 174 ns | n/a | 172 ns | n/a | n/a | n/a | 1.03 |
| cardinality | 13.6 ns | n/a | 1.00x (13.6 ns) | n/a | 0.97x (13.2 ns) | 1.82e+04x (248 us) | 3.23e+04x (440 us) | 1.03 |
| union_card | 45.9 ns | n/a | 1.00x (45.7 ns) | n/a | 2.34x (107 ns) | 4.7e+05x (21.6 ms) | 2.87e+04x (1.32 ms) | 1.07 |
| intersection_card | 42 ns | n/a | 1.00x (42 ns) | n/a | 2.56x (107 ns) | 5e+05x (21 ms) | 1.1e+04x (461 us) | 1.07 |
| difference_card | 44.5 ns | n/a | 1.00x (44.5 ns) | n/a | 2.40x (107 ns) | 4.73e+05x (21.1 ms) | 2.02e+04x (899 us) | 1.07 |
| union | 623 ns | n/a | 1.28x (798 ns) | n/a | 0.43x (268 ns) | 3.25e+05x (203 ms) | 1.26e+04x (7.87 ms) | 1.02 |
| intersection | 750 ns | n/a | 1.02x (762 ns) | n/a | 0.26x (194 ns) | 1.01e+05x (76.1 ms) | 3.94e+03x (2.95 ms) | 1.02 |
| difference | 550 ns | n/a | 1.17x (646 ns) | n/a | 0.27x (146 ns) | 2.41e+05x (132 ms) | 5.94e+03x (3.27 ms) | 1.03 |
| remove | 16.3 us | n/a | 1.54x (25.2 us) | n/a | 0.36x (5.95 us) | 0.01x (242 ns) | 0.02x (265 ns) | 1.04 |
| serialize | 32.3 ns | n/a | 1.09x (35.1 ns) | n/a | 0.63x (20.2 ns) | 1.36e+06x (44 ms) | 4.12e+04x (1.33 ms) | 1.04 |
| open_contains | 117 ns | n/a | 1.02x (119 ns) | n/a | 0.95x (111 ns) | 1.35x (158 ns) | 3.66e+04x (4.27 ms) | 1.01 |

Bytes per member (ratio = impl bytes / c-O3native bytes, above 1 = larger):

| size | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 |
|---|---|---|---|---|---|---|---|
| size_memory | 3.353e-08 B | 19.22x (6.445e-07 B) | 1.00x (3.353e-08 B) | 19.22x (6.445e-07 B) | 9.56x (3.204e-07 B) | 3.74e+06x (0.1254 B) | 3.66e+04x (0.001227 B) |
| size_serialized | 2.608e-08 B | n/a | 1.00x (2.608e-08 B) | n/a | 1.00x (2.608e-08 B) | 4.81e+06x (0.1254 B) | 8.26e+03x (0.0002155 B) |

## oltp

Ratio = impl time / c-O3native time (above 1 = slower).

| op | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 | spread |
|---|---|---|---|---|---|---|---|---|
| build_sorted | 139 ns | n/a | 1.12x (155 ns) | n/a | 0.19x (25.7 ns) | 0.02x (3.33 ns) | 0.11x (14.7 ns) | 1.05 |
| build_random | 21.9 us | n/a | 1.41x (30.9 us) | n/a | 0.02x (495 ns) | 0.00608x (133 ns) | 0.0041x (89.7 ns) | 1.01 |
| contains_rand | 24 us | 0.0047x (113 ns) | 1.37x (32.8 us) | 0.00496x (119 ns) | 0.00436x (105 ns) | 0.00174x (41.7 ns) | 0.00256x (61.4 ns) | 1.00 |
| contains_hit | 23.9 us | 0.00467x (112 ns) | 1.37x (32.7 us) | 0.00493x (118 ns) | 0.00427x (102 ns) | 0.00177x (42.4 ns) | 0.00257x (61.5 ns) | 1.00 |
| contains_asc | 11.5 ns | 2.45x (28.1 ns) | 1.45x (16.7 ns) | 2.94x (33.8 ns) | 1.77x (20.4 ns) | 0.49x (5.61 ns) | 3.03x (34.8 ns) | 1.01 |
| rank | 378 us | 0.00053x (200 ns) | 1.62x (611 us) | 0.000653x (247 ns) | 0.000358x (135 ns) | n/a | 0.00271x (1.03 us) | 1.01 |
| select | 34.7 us | 0.00488x (170 ns) | 2.93x (102 us) | 0.00678x (235 ns) | 0.00603x (209 ns) | n/a | 0.02x (842 ns) | 1.05 |
| next | 24.1 us | 0.01x (349 ns) | 1.50x (36.3 us) | 0.02x (462 ns) | 0.00482x (116 ns) | n/a | 0.00661x (159 ns) | 1.01 |
| locator_build | n/a | 757 us | n/a | 1.23 ms | n/a | n/a | n/a | 1.01 |
| iterate | 23.5 ns | n/a | 1.15x (27.1 ns) | n/a | 0.27x (6.25 ns) | 0.07x (1.68 ns) | 0.21x (4.89 ns) | 1.03 |
| cardinality | 1.81 ns | n/a | 0.85x (1.53 ns) | n/a | 0.29x (0.525 ns) | 180x (326 ns) | 1.29e+03x (2.33 us) | 1.04 |
| union_card | 63.2 us | n/a | 1.33x (83.8 us) | n/a | 1.33x (84 us) | 0.40x (25.4 us) | 0.51x (32.4 us) | 1.01 |
| intersection_card | 63.1 us | n/a | 1.32x (83.6 us) | n/a | 1.33x (84 us) | 0.40x (25.2 us) | 0.46x (29 us) | 1.01 |
| difference_card | 63 us | n/a | 1.33x (83.6 us) | n/a | 1.33x (83.9 us) | 0.40x (25.4 us) | 0.49x (30.6 us) | 1.01 |
| union | 1.56 ms | n/a | 1.05x (1.63 ms) | n/a | 0.23x (354 us) | 0.09x (142 us) | 0.07x (110 us) | 1.01 |
| intersection | 637 us | n/a | 1.12x (715 us) | n/a | 0.16x (103 us) | 0.04x (26 us) | 0.06x (39.2 us) | 1.01 |
| difference | 1.37 ms | n/a | 1.08x (1.49 ms) | n/a | 0.17x (229 us) | 0.09x (117 us) | 0.04x (59 us) | 1.01 |
| remove | 43.4 us | n/a | 1.38x (59.9 us) | n/a | 0.00616x (267 ns) | 0.000724x (31.4 ns) | 0.00382x (166 ns) | 1.03 |
| serialize | 49.1 us | n/a | 1.45x (70.9 us) | n/a | 0.84x (41.2 us) | 0.05x (2.63 us) | 0.16x (7.93 us) | 1.01 |
| open_contains | 346 us | n/a | 1.22x (423 us) | n/a | 1.48x (511 us) | 0.000368x (127 ns) | 0.09x (29.8 us) | 1.01 |

Bytes per member (ratio = impl bytes / c-O3native bytes, above 1 = larger):

| size | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 |
|---|---|---|---|---|---|---|---|
| size_memory | 9.619 B | 1.24x (11.95 B) | 1.00x (9.619 B) | 1.24x (11.95 B) | 1.40x (13.51 B) | 0.26x (2.469 B) | 0.32x (3.085 B) |
| size_serialized | 9.617 B | n/a | 1.00x (9.617 B) | n/a | 1.00x (9.617 B) | 0.26x (2.469 B) | 0.22x (2.1 B) |

## runs-u100000000-d0.1

Ratio = impl time / c-O3native time (above 1 = slower).

| op | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 | spread |
|---|---|---|---|---|---|---|---|---|
| build_sorted | 56.6 ns | n/a | 1.02x (57.5 ns) | n/a | 0.04x (2.26 ns) | 0.08x (4.28 ns) | 0.16x (9.26 ns) | 1.01 |
| build_random | 24.1 us | n/a | 1.42x (34.3 us) | n/a | 0.02x (581 ns) | 0.01x (242 ns) | 0.00445x (107 ns) | 1.04 |
| contains_rand | 3.98 us | 0.02x (98.6 ns) | 1.57x (6.24 us) | 0.02x (96.3 ns) | 0.02x (87.1 ns) | 0.02x (70.3 ns) | 0.03x (127 ns) | 1.01 |
| contains_hit | 3.94 us | 0.02x (97.8 ns) | 1.58x (6.21 us) | 0.02x (95.3 ns) | 0.02x (85.6 ns) | 0.02x (62 ns) | 0.03x (116 ns) | 1.01 |
| contains_asc | 10.6 ns | 2.12x (22.5 ns) | 1.26x (13.4 ns) | 2.19x (23.2 ns) | 1.60x (16.9 ns) | 1.00x (10.6 ns) | 7.60x (80.6 ns) | 1.01 |
| rank | 62.3 us | 0.00184x (114 ns) | 0.96x (59.5 us) | 0.00176x (110 ns) | 0.00138x (86 ns) | n/a | 0.14x (8.48 us) | 1.01 |
| select | 5.03 us | 0.02x (102 ns) | 1.88x (9.47 us) | 0.02x (105 ns) | 0.02x (122 ns) | n/a | 1.54x (7.76 us) | 1.01 |
| next | 3.85 us | 0.05x (203 ns) | 1.80x (6.94 us) | 0.05x (208 ns) | 0.02x (90.3 ns) | n/a | 0.05x (202 ns) | 1.03 |
| locator_build | n/a | 134 us | n/a | 126 us | n/a | n/a | n/a | 1.01 |
| iterate | 0.428 ns | n/a | 1.03x (0.443 ns) | n/a | 2.72x (1.17 ns) | 2.07x (0.887 ns) | 11.75x (5.03 ns) | 1.18 |
| cardinality | 13.6 ns | n/a | 1.00x (13.6 ns) | n/a | 0.96x (13.1 ns) | 103x (1.4 us) | 1.29e+03x (17.5 us) | 1.11 |
| union_card | 65 us | n/a | 1.53x (99.3 us) | n/a | 2.03x (132 us) | 10.59x (689 us) | 1.34x (87.4 us) | 1.02 |
| intersection_card | 65.1 us | n/a | 1.53x (99.6 us) | n/a | 2.03x (132 us) | 10.56x (688 us) | 0.61x (39.7 us) | 1.03 |
| difference_card | 65.1 us | n/a | 1.53x (99.6 us) | n/a | 2.03x (132 us) | 10.57x (688 us) | 0.95x (62 us) | 1.01 |
| union | 5 ms | n/a | 1.79x (8.93 ms) | n/a | 0.04x (178 us) | 0.36x (1.82 ms) | 0.04x (224 us) | 1.02 |
| intersection | 4.99 ms | n/a | 1.80x (8.96 ms) | n/a | 0.04x (175 us) | 0.31x (1.54 ms) | 0.05x (228 us) | 1.01 |
| difference | 317 us | n/a | 1.15x (364 us) | n/a | 0.50x (158 us) | 4.73x (1.5 ms) | 0.73x (231 us) | 1.01 |
| remove | 16.8 us | n/a | 1.62x (27.3 us) | n/a | 0.16x (2.63 us) | 0.00326x (54.8 ns) | 0.00642x (108 ns) | 1.02 |
| serialize | 15.3 us | n/a | 1.53x (23.4 us) | n/a | 0.41x (6.26 us) | 44.14x (675 us) | 3.23x (49.4 us) | 1.03 |
| open_contains | 87.3 us | n/a | 1.31x (114 us) | n/a | 1.20x (105 us) | 0.000905x (79 ns) | 1.70x (148 us) | 1.02 |

Bytes per member (ratio = impl bytes / c-O3native bytes, above 1 = larger):

| size | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 |
|---|---|---|---|---|---|---|---|
| size_memory | 0.004 B | 1.49x (0.005973 B) | 1.00x (0.004 B) | 1.49x (0.005973 B) | 1.74x (0.006966 B) | 190x (0.7597 B) | 2.12x (0.008488 B) |
| size_serialized | 0.003998 B | n/a | 1.00x (0.003998 B) | n/a | 0.97x (0.003869 B) | 190x (0.7597 B) | 0.36x (0.001435 B) |

## runs-u100000000-d0.5

Ratio = impl time / c-O3native time (above 1 = slower).

| op | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 | spread |
|---|---|---|---|---|---|---|---|---|
| build_sorted | 66.1 ns | n/a | 1.06x (70.2 ns) | n/a | 0.03x (2.29 ns) | 0.07x (4.55 ns) | 0.12x (8.16 ns) | 1.01 |
| build_random | 57.5 us | n/a | 1.61x (92.7 us) | n/a | 0.09x (4.93 us) | 0.00488x (281 ns) | 0.00174x (100 ns) | 1.01 |
| contains_rand | 19.7 us | 0.00648x (128 ns) | 1.57x (31 us) | 0.00682x (135 ns) | 0.00565x (111 ns) | 0.00358x (70.7 ns) | 0.01x (220 ns) | 1.02 |
| contains_hit | 19.6 us | 0.00605x (119 ns) | 1.56x (30.6 us) | 0.00639x (126 ns) | 0.00553x (109 ns) | 0.00352x (69 ns) | 0.01x (214 ns) | 1.01 |
| contains_asc | 10.5 ns | 2.60x (27.2 ns) | 1.22x (12.8 ns) | 2.69x (28.1 ns) | 2.07x (21.7 ns) | 0.54x (5.61 ns) | 14.27x (149 ns) | 1.03 |
| rank | 318 us | 0.000439x (140 ns) | 0.95x (302 us) | 0.00044x (140 ns) | 0.000352x (112 ns) | n/a | 0.06x (17.7 us) | 1.01 |
| select | 25.5 us | 0.0049x (125 ns) | 1.90x (48.3 us) | 0.00517x (132 ns) | 0.0058x (148 ns) | n/a | 0.63x (16 us) | 1.01 |
| next | 18.7 us | 0.01x (276 ns) | 1.86x (34.9 us) | 0.01x (280 ns) | 0.00638x (120 ns) | n/a | 0.02x (288 ns) | 1.02 |
| locator_build | n/a | 689 us | n/a | 650 us | n/a | n/a | n/a | 1.00 |
| iterate | 0.43 ns | n/a | 1.03x (0.444 ns) | n/a | 2.11x (0.906 ns) | 1.97x (0.849 ns) | 15.22x (6.55 ns) | 1.46 |
| cardinality | 13.6 ns | n/a | 1.00x (13.6 ns) | n/a | 0.97x (13.1 ns) | 608x (8.28 us) | 2.66e+03x (36.2 us) | 1.02 |
| union_card | 339 us | n/a | 1.51x (512 us) | n/a | 1.91x (648 us) | 2.93x (992 us) | 0.51x (172 us) | 1.02 |
| intersection_card | 342 us | n/a | 1.50x (513 us) | n/a | 1.90x (649 us) | 2.90x (993 us) | 0.25x (86.4 us) | 1.02 |
| difference_card | 343 us | n/a | 1.50x (513 us) | n/a | 1.89x (650 us) | 2.89x (992 us) | 0.38x (131 us) | 1.01 |
| union | 111 ms | n/a | 1.85x (206 ms) | n/a | 0.00769x (857 us) | 0.02x (1.92 ms) | 0.00333x (371 us) | 1.07 |
| intersection | 111 ms | n/a | 1.86x (206 ms) | n/a | 0.00763x (848 us) | 0.02x (1.86 ms) | 0.00324x (360 us) | 1.04 |
| difference | 1.62 ms | n/a | 1.14x (1.85 ms) | n/a | 0.48x (777 us) | 1.38x (2.24 ms) | 0.27x (437 us) | 1.01 |
| remove | 57.2 us | n/a | 1.52x (87.2 us) | n/a | 0.20x (11.5 us) | 0.00105x (59.8 ns) | 0.0023x (132 ns) | 1.01 |
| serialize | 81.7 us | n/a | 1.49x (122 us) | n/a | 0.38x (31 us) | 13.59x (1.11 ms) | 0.80x (65.2 us) | 1.03 |
| open_contains | 516 us | n/a | 1.23x (635 us) | n/a | 1.09x (562 us) | 0.000154x (79.3 ns) | 0.43x (220 us) | 1.01 |

Bytes per member (ratio = impl bytes / c-O3native bytes, above 1 = larger):

| size | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 |
|---|---|---|---|---|---|---|---|
| size_memory | 0.003972 B | 1.49x (0.00591 B) | 1.00x (0.003972 B) | 1.49x (0.00591 B) | 1.73x (0.006882 B) | 62.97x (0.2501 B) | 0.64x (0.002528 B) |
| size_serialized | 0.003971 B | n/a | 1.00x (0.003971 B) | n/a | 0.96x (0.003829 B) | 62.98x (0.2501 B) | 0.19x (0.0007537 B) |

## sparse64

Ratio = impl time / c-O3native time (above 1 = slower).

| op | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 | spread |
|---|---|---|---|---|---|---|---|---|
| build_sorted | 244 ns | n/a | 1.04x (254 ns) | n/a | 0.28x (68.4 ns) | 0.15x (37.1 ns) | 1.11x (272 ns) | 1.04 |
| build_random | 93.9 us | n/a | 1.64x (154 us) | n/a | 0.23x (22 us) | 0.05x (4.51 us) | 0.00417x (392 ns) | 1.07 |
| contains_rand | 463 us | 0.000435x (201 ns) | 1.67x (773 us) | 0.000438x (203 ns) | 0.000355x (164 ns) | 0.000383x (177 ns) | 0.02x (11.4 us) | 1.13 |
| contains_hit | 467 us | 0.000403x (188 ns) | 1.67x (780 us) | 0.000413x (193 ns) | 0.000351x (164 ns) | 0.000383x (179 ns) | 0.02x (11.5 us) | 1.12 |
| contains_asc | 15.5 ns | 3.09x (47.9 ns) | 1.30x (20.2 ns) | 3.25x (50.5 ns) | 2.61x (40.5 ns) | 1.72x (26.7 ns) | 732x (11.3 us) | 1.00 |
| rank | 7.22 ms | 4.38e-05x (316 ns) | 0.99x (7.17 ms) | 4.4e-05x (318 ns) | 2.33e-05x (168 ns) | n/a | 0.21x (1.54 ms) | 1.04 |
| select | 579 us | 0.000446x (258 ns) | 2.06x (1.19 ms) | 0.000465x (270 ns) | 0.000461x (267 ns) | n/a | 2.61x (1.51 ms) | 1.03 |
| next | 469 us | 0.00108x (506 ns) | 1.88x (882 us) | 0.0011x (517 ns) | 0.000363x (170 ns) | n/a | 0.02x (11.7 us) | 1.04 |
| locator_build | n/a | 15.5 ms | n/a | 15.4 ms | n/a | n/a | n/a | 1.01 |
| iterate | 40.2 ns | n/a | 1.16x (46.7 ns) | n/a | 0.09x (3.74 ns) | 0.06x (2.42 ns) | 0.64x (25.7 ns) | 1.04 |
| cardinality | 13.6 ns | n/a | 1.00x (13.6 ns) | n/a | 0.97x (13.1 ns) | 1.17e+04x (160 us) | 1.87e+05x (2.54 ms) | 1.03 |
| union_card | 2.56 ms | n/a | 1.28x (3.28 ms) | n/a | 1.30x (3.33 ms) | 0.76x (1.94 ms) | 4.85x (12.4 ms) | 1.01 |
| intersection_card | 2.56 ms | n/a | 1.28x (3.27 ms) | n/a | 1.30x (3.34 ms) | 0.72x (1.84 ms) | 2.79x (7.16 ms) | 1.01 |
| difference_card | 2.55 ms | n/a | 1.28x (3.28 ms) | n/a | 1.31x (3.34 ms) | 0.72x (1.84 ms) | 3.68x (9.39 ms) | 1.01 |
| union | 35.9 ms | n/a | 1.03x (37.1 ms) | n/a | 0.33x (11.8 ms) | 0.29x (10.4 ms) | 1.45x (51.9 ms) | 1.02 |
| intersection | 18.9 ms | n/a | 1.15x (21.7 ms) | n/a | 0.25x (4.64 ms) | 0.26x (4.99 ms) | 0.90x (17 ms) | 1.02 |
| difference | 24.5 ms | n/a | 1.11x (27.2 ms) | n/a | 0.23x (5.65 ms) | 0.09x (2.09 ms) | 0.81x (19.8 ms) | 1.03 |
| remove | 920 us | n/a | 1.66x (1.53 ms) | n/a | 0.19x (176 us) | 0.000233x (214 ns) | 0.00107x (985 ns) | 1.05 |
| serialize | 1.73 ms | n/a | 1.55x (2.69 ms) | n/a | 0.26x (446 us) | 0.20x (339 us) | 6.83x (11.8 ms) | 1.01 |
| open_contains | 9.66 ms | n/a | 1.29x (12.4 ms) | n/a | 1.29x (12.4 ms) | 1.89e-05x (182 ns) | 2.82x (27.2 ms) | 1.03 |

Bytes per member (ratio = impl bytes / c-O3native bytes, above 1 = larger):

| size | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 |
|---|---|---|---|---|---|---|---|
| size_memory | 24 B | 2.47x (59.17 B) | 1.00x (24 B) | 2.47x (59.17 B) | 1.67x (40.03 B) | 1.33x (32 B) | 3.88x (93.08 B) |
| size_serialized | 24 B | n/a | 1.00x (24 B) | n/a | 1.00x (24 B) | 1.33x (32 B) | 0.92x (22 B) |

## uniform-u100000000-d0.0001

Ratio = impl time / c-O3native time (above 1 = slower).

| op | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 | spread |
|---|---|---|---|---|---|---|---|---|
| build_sorted | 203 ns | n/a | 1.04x (212 ns) | n/a | 0.26x (53 ns) | 0.04x (8.77 ns) | 0.25x (51.5 ns) | 1.02 |
| build_random | 16.9 us | n/a | 1.65x (27.9 us) | n/a | 0.20x (3.31 us) | 0.02x (319 ns) | 0.00691x (117 ns) | 1.01 |
| contains_rand | 27.5 us | 0.00435x (120 ns) | 1.69x (46.4 us) | 0.00466x (128 ns) | 0.00408x (112 ns) | 0.00352x (96.8 ns) | 0.00502x (138 ns) | 1.34 |
| contains_hit | 28 us | 0.00425x (119 ns) | 1.67x (46.6 us) | 0.00455x (127 ns) | 0.00397x (111 ns) | 0.0034x (95.1 ns) | 0.00491x (137 ns) | 1.35 |
| contains_asc | 11.4 ns | 2.41x (27.5 ns) | 1.38x (15.8 ns) | 2.61x (29.8 ns) | 1.89x (21.6 ns) | 0.89x (10.2 ns) | 6.34x (72.4 ns) | 1.41 |
| rank | 439 us | 0.000473x (208 ns) | 1.00x (439 us) | 0.000467x (205 ns) | 0.00026x (114 ns) | n/a | 0.02x (9.39 us) | 1.28 |
| select | 36.9 us | 0.00408x (150 ns) | 2.03x (74.9 us) | 0.00454x (167 ns) | 0.00501x (185 ns) | n/a | 0.23x (8.3 us) | 1.31 |
| next | 27.9 us | 0.01x (335 ns) | 1.89x (52.9 us) | 0.01x (344 ns) | 0.00419x (117 ns) | n/a | 0.0071x (198 ns) | 1.29 |
| locator_build | n/a | 926 us | n/a | 918 us | n/a | n/a | n/a | 1.01 |
| iterate | 37.5 ns | n/a | 1.20x (44.9 ns) | n/a | 0.11x (4.06 ns) | 0.06x (2.19 ns) | 0.23x (8.7 ns) | 1.04 |
| cardinality | 13.6 ns | n/a | 1.00x (13.6 ns) | n/a | 0.97x (13.2 ns) | 66.51x (905 ns) | 1.16e+03x (15.8 us) | 1.67 |
| union_card | 116 us | n/a | 1.63x (189 us) | n/a | 2.07x (240 us) | 0.28x (32.9 us) | 0.99x (114 us) | 1.11 |
| intersection_card | 117 us | n/a | 1.62x (189 us) | n/a | 2.06x (240 us) | 0.27x (31.9 us) | 0.71x (83.1 us) | 1.11 |
| difference_card | 116 us | n/a | 1.63x (189 us) | n/a | 2.06x (239 us) | 0.26x (29.8 us) | 0.84x (98 us) | 1.06 |
| union | 3.06 ms | n/a | 1.05x (3.22 ms) | n/a | 0.15x (458 us) | 0.03x (90.7 us) | 0.14x (419 us) | 1.02 |
| intersection | 2.33 ms | n/a | 1.13x (2.64 ms) | n/a | 0.15x (359 us) | 0.04x (100 us) | 0.14x (334 us) | 1.01 |
| difference | 2.7 ms | n/a | 1.13x (3.06 ms) | n/a | 0.15x (406 us) | 0.01x (37.2 us) | 0.12x (329 us) | 1.04 |
| remove | 44.5 us | n/a | 1.69x (75.2 us) | n/a | 0.08x (3.56 us) | 0.00199x (88.4 ns) | 0.00189x (84.3 ns) | 1.06 |
| serialize | 114 us | n/a | 1.61x (184 us) | n/a | 0.37x (42 us) | 0.02x (2.2 us) | 0.47x (54.1 us) | 3.06 |
| open_contains | 706 us | n/a | 1.30x (921 us) | n/a | 1.30x (916 us) | 0.000151x (107 ns) | 0.30x (210 us) | 1.17 |

Bytes per member (ratio = impl bytes / c-O3native bytes, above 1 = larger):

| size | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 |
|---|---|---|---|---|---|---|---|
| size_memory | 19.25 B | 1.40x (27.01 B) | 1.00x (19.25 B) | 1.40x (27.01 B) | 1.65x (31.69 B) | 0.30x (5.819 B) | 0.59x (11.35 B) |
| size_serialized | 19.25 B | n/a | 1.00x (19.25 B) | n/a | 1.00x (19.25 B) | 0.30x (5.819 B) | 0.16x (3.048 B) |

## uniform-u100000000-d0.001

Ratio = impl time / c-O3native time (above 1 = slower).

| op | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 | spread |
|---|---|---|---|---|---|---|---|---|
| build_sorted | 165 ns | n/a | 1.09x (180 ns) | n/a | 0.24x (40.1 ns) | 0.02x (3.1 ns) | 0.10x (16.1 ns) | 1.02 |
| build_random | 62.6 us | n/a | 1.64x (103 us) | n/a | 0.12x (7.22 us) | 0.00458x (287 ns) | 0.00165x (103 ns) | 1.01 |
| contains_rand | 129 us | 0.00116x (149 ns) | 1.67x (215 us) | 0.0012x (154 ns) | 0.00107x (138 ns) | 0.000874x (113 ns) | 0.000999x (129 ns) | 1.03 |
| contains_hit | 131 us | 0.00111x (146 ns) | 1.67x (220 us) | 0.00115x (151 ns) | 0.00103x (136 ns) | 0.000859x (113 ns) | 0.000979x (129 ns) | 1.04 |
| contains_asc | 12.7 ns | 2.85x (36.3 ns) | 1.30x (16.6 ns) | 3.05x (38.8 ns) | 2.40x (30.5 ns) | 1.12x (14.2 ns) | 6.08x (77.2 ns) | 1.01 |
| rank | 2.53 ms | 9.1e-05x (231 ns) | 1.04x (2.64 ms) | 9.2e-05x (233 ns) | 6.33e-05x (160 ns) | n/a | 0.00373x (9.46 us) | 1.12 |
| select | 338 us | 0.000652x (220 ns) | 1.70x (575 us) | 0.000723x (244 ns) | 0.00077x (260 ns) | n/a | 0.02x (8.28 us) | 1.12 |
| next | 131 us | 0.00307x (402 ns) | 1.90x (249 us) | 0.00318x (417 ns) | 0.00114x (149 ns) | n/a | 0.00165x (217 ns) | 1.07 |
| locator_build | n/a | 5.2 ms | n/a | 5.36 ms | n/a | n/a | n/a | 1.01 |
| iterate | 32.4 ns | n/a | 1.17x (37.8 ns) | n/a | 0.22x (6.99 ns) | 0.03x (0.992 ns) | 0.15x (4.89 ns) | 1.05 |
| cardinality | 13.6 ns | n/a | 1.00x (13.5 ns) | n/a | 0.97x (13.1 ns) | 83.08x (1.13 us) | 1.17e+03x (15.9 us) | 1.01 |
| union_card | 1.08 ms | n/a | 1.50x (1.61 ms) | n/a | 1.31x (1.41 ms) | 0.15x (162 us) | 0.17x (179 us) | 1.03 |
| intersection_card | 1.08 ms | n/a | 1.49x (1.61 ms) | n/a | 1.30x (1.41 ms) | 0.15x (158 us) | 0.14x (147 us) | 1.05 |
| difference_card | 1.08 ms | n/a | 1.50x (1.62 ms) | n/a | 1.31x (1.41 ms) | 0.15x (158 us) | 0.15x (163 us) | 1.04 |
| union | 20.6 ms | n/a | 1.04x (21.4 ms) | n/a | 0.12x (2.57 ms) | 0.02x (374 us) | 0.04x (874 us) | 1.05 |
| intersection | 15.5 ms | n/a | 1.07x (16.6 ms) | n/a | 0.14x (2.25 ms) | 0.02x (262 us) | 0.03x (429 us) | 1.05 |
| difference | 18 ms | n/a | 1.10x (19.9 ms) | n/a | 0.14x (2.49 ms) | 0.01x (262 us) | 0.02x (429 us) | 1.05 |
| remove | 238 us | n/a | 1.68x (401 us) | n/a | 0.01x (2.89 us) | 0.000487x (116 ns) | 0.000474x (113 ns) | 1.10 |
| serialize | 606 us | n/a | 1.54x (930 us) | n/a | 1.19x (720 us) | 0.02x (13.6 us) | 0.11x (64.7 us) | 1.59 |
| open_contains | 4.69 ms | n/a | 1.24x (5.81 ms) | n/a | 1.55x (7.25 ms) | 2.61e-05x (123 ns) | 0.05x (242 us) | 1.04 |

Bytes per member (ratio = impl bytes / c-O3native bytes, above 1 = larger):

| size | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 |
|---|---|---|---|---|---|---|---|
| size_memory | 12.5 B | 1.29x (16.15 B) | 1.00x (12.5 B) | 1.29x (16.15 B) | 1.47x (18.34 B) | 0.19x (2.382 B) | 0.23x (2.92 B) |
| size_serialized | 12.5 B | n/a | 1.00x (12.5 B) | n/a | 1.00x (12.5 B) | 0.19x (2.382 B) | 0.17x (2.105 B) |

## uniform-u100000000-d0.01

Ratio = impl time / c-O3native time (above 1 = slower).

| op | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 | spread |
|---|---|---|---|---|---|---|---|---|
| build_sorted | 120 ns | n/a | 1.15x (139 ns) | n/a | 0.12x (14.4 ns) | 0.02x (2.57 ns) | 0.08x (9.95 ns) | 1.10 |
| build_random | 73.5 us | n/a | 1.62x (119 us) | n/a | 0.14x (9.99 us) | 0.00394x (290 ns) | 0.00143x (105 ns) | 1.04 |
| contains_rand | 328 us | 0.000524x (172 ns) | 1.26x (414 us) | 0.00053x (174 ns) | 0.000456x (150 ns) | 0.000488x (160 ns) | 0.000469x (154 ns) | 1.13 |
| contains_hit | 300 us | 0.000498x (149 ns) | 1.27x (380 us) | 0.000514x (154 ns) | 0.000462x (139 ns) | 0.000536x (161 ns) | 0.000512x (154 ns) | 1.13 |
| contains_asc | 19 ns | 2.42x (46 ns) | 1.19x (22.5 ns) | 2.54x (48.3 ns) | 2.08x (39.4 ns) | 0.99x (18.7 ns) | 4.56x (86.6 ns) | 1.00 |
| rank | 8.17 ms | 4.43e-05x (362 ns) | 1.13x (9.19 ms) | 4.59e-05x (375 ns) | 2.35e-05x (192 ns) | n/a | 0.00117x (9.52 us) | 1.11 |
| select | 564 us | 0.000538x (304 ns) | 1.56x (879 us) | 0.000605x (341 ns) | 0.000602x (340 ns) | n/a | 0.01x (8.36 us) | 1.04 |
| next | 327 us | 0.00185x (604 ns) | 1.37x (447 us) | 0.00201x (658 ns) | 0.00051x (167 ns) | n/a | 0.00085x (278 ns) | 1.09 |
| locator_build | n/a | 16.1 ms | n/a | 18.1 ms | n/a | n/a | n/a | 1.00 |
| iterate | 17.6 ns | n/a | 1.14x (20.1 ns) | n/a | 0.30x (5.32 ns) | 0.05x (0.851 ns) | 0.25x (4.4 ns) | 1.06 |
| cardinality | 13.6 ns | n/a | 1.00x (13.6 ns) | n/a | 0.97x (13.2 ns) | 88.17x (1.2 us) | 1.17e+03x (15.9 us) | 1.10 |
| union_card | 3.22 ms | n/a | 2.25x (7.24 ms) | n/a | 0.78x (2.53 ms) | 0.46x (1.48 ms) | 0.20x (649 us) | 1.01 |
| intersection_card | 3.23 ms | n/a | 2.25x (7.26 ms) | n/a | 0.78x (2.52 ms) | 0.46x (1.48 ms) | 0.19x (612 us) | 1.01 |
| difference_card | 3.22 ms | n/a | 2.25x (7.24 ms) | n/a | 0.78x (2.52 ms) | 0.46x (1.48 ms) | 0.20x (631 us) | 1.00 |
| union | 64.9 ms | n/a | 1.09x (70.5 ms) | n/a | 0.09x (5.77 ms) | 0.05x (3.09 ms) | 0.05x (2.95 ms) | 1.03 |
| intersection | 45.4 ms | n/a | 1.11x (50.6 ms) | n/a | 0.19x (8.44 ms) | 0.04x (1.9 ms) | 0.03x (1.23 ms) | 1.34 |
| difference | 55.2 ms | n/a | 1.12x (62.1 ms) | n/a | 0.16x (8.71 ms) | 0.05x (2.52 ms) | 0.02x (976 us) | 1.07 |
| remove | 584 us | n/a | 1.28x (745 us) | n/a | 0.00063x (368 ns) | 0.000326x (190 ns) | 0.000362x (211 ns) | 1.13 |
| serialize | 2.39 ms | n/a | 1.14x (2.73 ms) | n/a | 0.49x (1.17 ms) | 0.08x (198 us) | 0.11x (270 us) | 1.03 |
| open_contains | 15.5 ms | n/a | 1.09x (16.9 ms) | n/a | 1.59x (24.6 ms) | 1.26e-05x (195 ns) | 0.03x (513 us) | 1.03 |

Bytes per member (ratio = impl bytes / c-O3native bytes, above 1 = larger):

| size | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 |
|---|---|---|---|---|---|---|---|
| size_memory | 5.776 B | 1.07x (6.197 B) | 1.00x (5.776 B) | 1.07x (6.197 B) | 1.12x (6.451 B) | 0.35x (2.038 B) | 0.36x (2.086 B) |
| size_serialized | 5.776 B | n/a | 1.00x (5.776 B) | n/a | 1.00x (5.776 B) | 0.35x (2.038 B) | 0.35x (2.011 B) |

## uniform-u100000000-d0.1

Ratio = impl time / c-O3native time (above 1 = slower).

| op | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 | spread |
|---|---|---|---|---|---|---|---|---|
| build_sorted | 98.3 ns | n/a | 1.14x (112 ns) | n/a | 0.03x (2.54 ns) | 0.04x (3.76 ns) | 0.10x (9.64 ns) | 1.10 |
| build_random | 74.3 us | n/a | 1.62x (120 us) | n/a | 0.14x (10.2 us) | 0.00388x (288 ns) | 0.00136x (101 ns) | 1.01 |
| contains_rand | 226 us | 0.000678x (153 ns) | 1.27x (287 us) | 0.000705x (159 ns) | 0.000617x (139 ns) | 0.000309x (69.8 ns) | 0.000499x (113 ns) | 1.03 |
| contains_hit | 220 us | 0.000684x (151 ns) | 1.27x (279 us) | 0.000712x (157 ns) | 0.00063x (139 ns) | 0.000316x (69.6 ns) | 0.000502x (110 ns) | 1.01 |
| contains_asc | 12.6 ns | 2.86x (35.9 ns) | 1.41x (17.8 ns) | 3.35x (42.1 ns) | 2.22x (28 ns) | 0.44x (5.58 ns) | 5.72x (72 ns) | 1.02 |
| rank | 3.1 ms | 8.68e-05x (269 ns) | 1.79x (5.54 ms) | 0.000101x (314 ns) | 6.19e-05x (192 ns) | n/a | 0.00317x (9.84 us) | 1.01 |
| select | 268 us | 0.000951x (255 ns) | 3.27x (877 us) | 0.00114x (306 ns) | 0.00107x (286 ns) | n/a | 0.03x (8.66 us) | 1.01 |
| next | 226 us | 0.00198x (447 ns) | 1.42x (320 us) | 0.00248x (560 ns) | 0.000661x (149 ns) | n/a | 0.000993x (224 ns) | 1.02 |
| locator_build | n/a | 6.3 ms | n/a | 11.3 ms | n/a | n/a | n/a | 1.01 |
| iterate | 4.13 ns | n/a | 1.17x (4.84 ns) | n/a | 0.62x (2.58 ns) | 0.59x (2.46 ns) | 2.47x (10.2 ns) | 1.05 |
| cardinality | 13.6 ns | n/a | 1.00x (13.6 ns) | n/a | 0.97x (13.1 ns) | 614x (8.35 us) | 1.29e+03x (17.6 us) | 1.02 |
| union_card | 4.98 ms | n/a | 2.80x (14 ms) | n/a | 0.75x (3.73 ms) | 0.19x (966 us) | 0.21x (1.06 ms) | 1.03 |
| intersection_card | 4.98 ms | n/a | 2.81x (14 ms) | n/a | 0.75x (3.74 ms) | 0.19x (967 us) | 0.20x (991 us) | 1.04 |
| difference_card | 4.99 ms | n/a | 2.80x (14 ms) | n/a | 0.74x (3.69 ms) | 0.19x (966 us) | 0.20x (1.02 ms) | 1.02 |
| union | 30 ms | n/a | 1.20x (35.9 ms) | n/a | 0.24x (7.14 ms) | 0.07x (2.17 ms) | 0.15x (4.61 ms) | 1.02 |
| intersection | 24.3 ms | n/a | 1.27x (30.9 ms) | n/a | 0.33x (7.99 ms) | 0.76x (18.5 ms) | 0.92x (22.5 ms) | 1.01 |
| difference | 24 ms | n/a | 1.27x (30.4 ms) | n/a | 0.35x (8.45 ms) | 0.09x (2.2 ms) | 0.40x (9.51 ms) | 1.02 |
| remove | 397 us | n/a | 1.29x (512 us) | n/a | 0.000941x (374 ns) | 0.000165x (65.5 ns) | 0.000168x (66.6 ns) | 1.02 |
| serialize | 2.32 ms | n/a | 1.03x (2.4 ms) | n/a | 0.52x (1.21 ms) | 0.46x (1.07 ms) | 0.50x (1.15 ms) | 1.01 |
| open_contains | 11.2 ms | n/a | 1.08x (12.1 ms) | n/a | 0.60x (6.7 ms) | 7.48e-06x (84.1 ns) | 0.36x (4.02 ms) | 1.01 |

Bytes per member (ratio = impl bytes / c-O3native bytes, above 1 = larger):

| size | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 |
|---|---|---|---|---|---|---|---|
| size_memory | 1.154 B | 1.04x (1.196 B) | 1.00x (1.154 B) | 1.04x (1.196 B) | 1.06x (1.226 B) | 0.94x (1.09 B) | 0.95x (1.099 B) |
| size_serialized | 1.154 B | n/a | 1.00x (1.154 B) | n/a | 1.00x (1.154 B) | 0.94x (1.09 B) | 0.94x (1.088 B) |

## uniform-u100000000-d0.5

Ratio = impl time / c-O3native time (above 1 = slower).

| op | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 | spread |
|---|---|---|---|---|---|---|---|---|
| build_sorted | 89.3 ns | n/a | 1.11x (99.3 ns) | n/a | 0.03x (2.3 ns) | 0.05x (4.31 ns) | 0.09x (8.07 ns) | 1.01 |
| build_random | 74.6 us | n/a | 1.62x (121 us) | n/a | 0.14x (10.3 us) | 0.00384x (287 ns) | 0.00135x (101 ns) | 1.06 |
| contains_rand | 208 us | 0.000737x (153 ns) | 1.31x (272 us) | 0.000769x (160 ns) | 0.000671x (139 ns) | 0.000336x (69.8 ns) | 0.000545x (113 ns) | 1.01 |
| contains_hit | 181 us | 0.00082x (149 ns) | 1.34x (242 us) | 0.000856x (155 ns) | 0.000754x (137 ns) | 0.000379x (68.8 ns) | 0.000607x (110 ns) | 1.03 |
| contains_asc | 12.6 ns | 2.85x (35.8 ns) | 1.42x (17.8 ns) | 3.35x (42.1 ns) | 2.22x (27.9 ns) | 0.44x (5.58 ns) | 5.68x (71.3 ns) | 1.01 |
| rank | 3.08 ms | 8.71e-05x (268 ns) | 1.80x (5.54 ms) | 0.000101x (312 ns) | 6.22e-05x (191 ns) | n/a | 0.0032x (9.83 us) | 1.01 |
| select | 235 us | 0.00107x (252 ns) | 3.44x (809 us) | 0.00132x (310 ns) | 0.00123x (289 ns) | n/a | 0.03x (7.91 us) | 1.02 |
| next | 207 us | 0.00214x (444 ns) | 1.47x (305 us) | 0.00272x (564 ns) | 0.00068x (141 ns) | n/a | 0.00107x (222 ns) | 1.02 |
| locator_build | n/a | 6.27 ms | n/a | 11.3 ms | n/a | n/a | n/a | 1.01 |
| iterate | 1.57 ns | n/a | 1.03x (1.62 ns) | n/a | 0.70x (1.1 ns) | 0.78x (1.23 ns) | 5.02x (7.91 ns) | 1.04 |
| cardinality | 13.6 ns | n/a | 1.00x (13.6 ns) | n/a | 0.97x (13.2 ns) | 613x (8.34 us) | 1.3e+03x (17.7 us) | 1.03 |
| union_card | 4.93 ms | n/a | 2.83x (14 ms) | n/a | 0.79x (3.91 ms) | 0.19x (961 us) | 0.22x (1.06 ms) | 1.02 |
| intersection_card | 4.93 ms | n/a | 2.83x (14 ms) | n/a | 0.80x (3.93 ms) | 0.20x (962 us) | 0.20x (994 us) | 1.02 |
| difference_card | 4.93 ms | n/a | 2.83x (14 ms) | n/a | 0.80x (3.92 ms) | 0.19x (962 us) | 0.21x (1.02 ms) | 1.01 |
| union | 29.8 ms | n/a | 1.20x (35.8 ms) | n/a | 0.27x (8.14 ms) | 0.07x (2 ms) | 0.16x (4.66 ms) | 1.02 |
| intersection | 23.5 ms | n/a | 1.27x (29.9 ms) | n/a | 0.35x (8.16 ms) | 0.08x (1.94 ms) | 0.20x (4.71 ms) | 1.02 |
| difference | 23.4 ms | n/a | 1.29x (30.4 ms) | n/a | 0.35x (8.15 ms) | 0.09x (2.19 ms) | 0.20x (4.65 ms) | 1.01 |
| remove | 354 us | n/a | 1.35x (477 us) | n/a | 0.00115x (407 ns) | 0.000165x (58.6 ns) | 0.000187x (66.3 ns) | 1.03 |
| serialize | 2.15 ms | n/a | 1.03x (2.21 ms) | n/a | 0.56x (1.2 ms) | 0.50x (1.07 ms) | 0.55x (1.17 ms) | 1.02 |
| open_contains | 11.1 ms | n/a | 1.09x (12 ms) | n/a | 0.69x (7.66 ms) | 7.57e-06x (83.8 ns) | 0.37x (4.04 ms) | 1.02 |

Bytes per member (ratio = impl bytes / c-O3native bytes, above 1 = larger):

| size | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 |
|---|---|---|---|---|---|---|---|
| size_memory | 0.2452 B | 1.04x (0.2543 B) | 1.00x (0.2452 B) | 1.04x (0.2543 B) | 1.06x (0.2597 B) | 0.94x (0.2315 B) | 0.95x (0.2333 B) |
| size_serialized | 0.2452 B | n/a | 1.00x (0.2452 B) | n/a | 1.00x (0.2452 B) | 0.94x (0.2315 B) | 0.94x (0.231 B) |

## weather_sept_85

Ratio = impl time / c-O3native time (above 1 = slower).

| op | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 | spread |
|---|---|---|---|---|---|---|---|---|
| build_sorted | 66.3 ns | n/a | 1.12x (74.5 ns) | n/a | 0.05x (3.1 ns) | 0.05x (3.34 ns) | 0.13x (8.64 ns) | 1.07 |
| build_random | 1.84 us | n/a | 1.56x (2.86 us) | n/a | 0.13x (245 ns) | 0.08x (144 ns) | 0.08x (145 ns) | 1.01 |
| contains_rand | 1.55 us | 0.06x (85.8 ns) | 1.66x (2.57 us) | 0.06x (89 ns) | 0.05x (73.8 ns) | 0.01x (18.7 ns) | 0.03x (39.3 ns) | 1.01 |
| contains_hit | 1.41 us | 0.06x (85 ns) | 1.66x (2.33 us) | 0.06x (88 ns) | 0.05x (69.7 ns) | 0.01x (18.4 ns) | 0.03x (38.7 ns) | 1.01 |
| contains_asc | 11.1 ns | 2.01x (22.4 ns) | 1.47x (16.4 ns) | 2.50x (27.9 ns) | 1.32x (14.7 ns) | 0.50x (5.55 ns) | 0.69x (7.66 ns) | 1.00 |
| rank | 33.5 us | 0.00485x (162 ns) | 1.70x (57.1 us) | 0.00623x (209 ns) | 0.00289x (96.8 ns) | n/a | 0.00722x (242 ns) | 1.01 |
| select | 2.33 us | 0.06x (133 ns) | 3.85x (9 us) | 0.09x (212 ns) | 0.06x (149 ns) | n/a | 0.21x (492 ns) | 1.01 |
| next | 1.6 us | 0.18x (283 ns) | 1.85x (2.97 us) | 0.25x (408 ns) | 0.05x (72.4 ns) | n/a | 0.06x (100 ns) | 1.02 |
| locator_build | n/a | 68.8 us | n/a | 118 us | n/a | n/a | n/a | 1.01 |
| iterate | 3.67 ns | n/a | 1.13x (4.13 ns) | n/a | 0.56x (2.07 ns) | 0.41x (1.52 ns) | 2.13x (7.81 ns) | 1.01 |
| cardinality | 1.81 ns | n/a | 0.85x (1.53 ns) | n/a | 0.29x (0.524 ns) | 7.99x (14.4 ns) | 114x (206 ns) | 1.06 |
| union_card | 18 us | n/a | 2.00x (35.9 us) | n/a | 0.79x (14.3 us) | 0.52x (9.4 us) | 0.72x (12.9 us) | 1.01 |
| intersection_card | 17.9 us | n/a | 2.01x (35.9 us) | n/a | 0.80x (14.3 us) | 0.52x (9.4 us) | 0.70x (12.5 us) | 1.01 |
| difference_card | 17.9 us | n/a | 2.01x (36 us) | n/a | 0.80x (14.3 us) | 0.53x (9.42 us) | 0.71x (12.7 us) | 1.01 |
| union | 269 us | n/a | 1.14x (307 us) | n/a | 0.33x (89.4 us) | 0.12x (32.5 us) | 0.13x (34.8 us) | 1.01 |
| intersection | 169 us | n/a | 1.08x (184 us) | n/a | 0.19x (31.9 us) | 0.09x (14.4 us) | 0.11x (19.2 us) | 1.01 |
| difference | 262 us | n/a | 1.13x (296 us) | n/a | 0.24x (62.1 us) | 0.13x (34.9 us) | 0.09x (24.7 us) | 1.01 |
| remove | 2.87 us | n/a | 1.69x (4.86 us) | n/a | 0.08x (216 ns) | 0.00338x (9.68 ns) | 0.01x (39.6 ns) | 1.02 |
| serialize | 11.9 us | n/a | 1.20x (14.3 us) | n/a | 0.69x (8.21 us) | 0.32x (3.86 us) | 0.38x (4.47 us) | 1.00 |
| open_contains | 80.1 us | n/a | 1.12x (89.7 us) | n/a | 1.30x (104 us) | 0.00109x (87 ns) | 0.13x (10.7 us) | 1.02 |

Bytes per member (ratio = impl bytes / c-O3native bytes, above 1 = larger):

| size | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 |
|---|---|---|---|---|---|---|---|
| size_memory | 0.923 B | 1.06x (0.9809 B) | 1.00x (0.923 B) | 1.06x (0.9809 B) | 1.11x (1.021 B) | 0.76x (0.6984 B) | 0.75x (0.6918 B) |
| size_serialized | 0.9227 B | n/a | 1.00x (0.9227 B) | n/a | 1.00x (0.9226 B) | 0.76x (0.6983 B) | 0.73x (0.6728 B) |

## wikileaks-noquotes

Ratio = impl time / c-O3native time (above 1 = slower).

| op | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 | spread |
|---|---|---|---|---|---|---|---|---|
| build_sorted | 64.6 ns | n/a | 1.05x (67.7 ns) | n/a | 0.16x (10.2 ns) | 0.05x (2.97 ns) | 0.26x (16.5 ns) | 1.01 |
| build_random | 2.19 us | n/a | 1.67x (3.65 us) | n/a | 0.10x (229 ns) | 0.06x (140 ns) | 0.05x (104 ns) | 1.03 |
| contains_rand | 1.91 us | 0.05x (86 ns) | 1.66x (3.16 us) | 0.05x (87.9 ns) | 0.04x (72.6 ns) | 0.04x (76.2 ns) | 0.04x (85.7 ns) | 1.00 |
| contains_hit | 2.3 us | 0.04x (81.7 ns) | 1.67x (3.83 us) | 0.04x (83.4 ns) | 0.03x (65.8 ns) | 0.04x (82.3 ns) | 0.04x (91.3 ns) | 1.01 |
| contains_asc | 10.6 ns | 2.02x (21.4 ns) | 1.39x (14.7 ns) | 2.29x (24.3 ns) | 1.42x (15 ns) | 1.74x (18.4 ns) | 1.81x (19.1 ns) | 1.04 |
| rank | 42.1 us | 0.00402x (169 ns) | 1.06x (44.6 us) | 0.00417x (175 ns) | 0.00202x (85 ns) | n/a | 0.00984x (414 ns) | 1.03 |
| select | 3.08 us | 0.04x (135 ns) | 2.29x (7.07 us) | 0.05x (165 ns) | 0.06x (182 ns) | n/a | 0.16x (507 ns) | 1.01 |
| next | 1.98 us | 0.14x (285 ns) | 1.86x (3.67 us) | 0.15x (307 ns) | 0.04x (77.7 ns) | n/a | 0.07x (138 ns) | 1.01 |
| locator_build | n/a | 95.2 us | n/a | 102 us | n/a | n/a | n/a | 1.01 |
| iterate | 9.51 ns | n/a | 1.14x (10.8 ns) | n/a | 0.37x (3.56 ns) | 0.10x (0.908 ns) | 0.90x (8.6 ns) | 1.03 |
| cardinality | 1.8 ns | n/a | 0.84x (1.52 ns) | n/a | 0.29x (0.524 ns) | 5.23x (9.44 ns) | 158x (286 ns) | 1.11 |
| union_card | 1.32 us | n/a | 1.48x (1.95 us) | n/a | 0.71x (935 ns) | 0.60x (798 ns) | 1.53x (2.02 us) | 1.05 |
| intersection_card | 1.32 us | n/a | 1.48x (1.95 us) | n/a | 0.71x (933 ns) | 0.58x (772 ns) | 0.76x (1.01 us) | 1.04 |
| difference_card | 1.32 us | n/a | 1.48x (1.96 us) | n/a | 0.71x (934 ns) | 0.61x (801 ns) | 1.15x (1.52 us) | 1.02 |
| union | 35.9 us | n/a | 1.04x (37.4 us) | n/a | 0.37x (13.2 us) | 0.10x (3.53 us) | 0.17x (6.24 us) | 1.01 |
| intersection | 8.58 us | n/a | 1.15x (9.86 us) | n/a | 0.14x (1.2 us) | 0.09x (740 ns) | 0.15x (1.33 us) | 1.01 |
| difference | 36.3 us | n/a | 1.06x (38.5 us) | n/a | 0.20x (7.23 us) | 0.04x (1.58 us) | 0.11x (4.1 us) | 1.01 |
| remove | 3.78 us | n/a | 1.70x (6.43 us) | n/a | 0.04x (158 ns) | 0.03x (100 ns) | 0.05x (189 ns) | 1.01 |
| serialize | 1.36 us | n/a | 1.58x (2.15 us) | n/a | 0.99x (1.35 us) | 0.09x (124 ns) | 0.51x (699 ns) | 1.42 |
| open_contains | 10.8 us | n/a | 1.25x (13.4 us) | n/a | 1.59x (17.1 us) | 0.00536x (57.7 ns) | 0.19x (2.01 us) | 1.01 |

Bytes per member (ratio = impl bytes / c-O3native bytes, above 1 = larger):

| size | c-O3native | c-O3native+loc | c-O2portable | c-O2portable+loc | zig-sm | zroar | croaring64 |
|---|---|---|---|---|---|---|---|
| size_memory | 2.596 B | 1.35x (3.514 B) | 1.00x (2.596 B) | 1.35x (3.515 B) | 1.47x (3.827 B) | 0.86x (2.239 B) | 0.59x (1.544 B) |
| size_serialized | 2.581 B | n/a | 1.00x (2.581 B) | n/a | 1.00x (2.58 B) | 0.87x (2.235 B) | 0.29x (0.7451 B) |


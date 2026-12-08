# human32 error report

Historically exposed fixed regression benchmark.
Candidate receipt: ad-detection-model/runs/structure-model/swift-human32/grade/candidate-receipt.json

Ad recall: 0.9115046771470523; content lost: 145.260s; complete ads: 0/150; complete breaks: 0/150

## Coverage blockers

- paid_host_read: 0/5 explicit creatives; 11/3 episodes
- paid_host_read: 33 ads lack explicit creative IDs
- paid_produced: 0/5 explicit creatives; 21/3 episodes
- paid_produced: 102 ads lack explicit creative IDs
- dynamically_inserted: 0/5 explicit creatives; 0/3 episodes
- dynamically_inserted: recall below 0.90 or unavailable
- short_ads: 0/3 explicit creatives; 5/0 episodes
- short_ads: 5 ads lack explicit creative IDs
- dynamically_inserted: 150 ads lack explicit boolean DAI status
- multi_creative_breaks: 0/3 explicitly identified breaks; complete rate None

## r001-the-daily-1200361736 (The Daily)

Duration 1621.368s; residual ads 3.120s; wrongly skipped content 0.000s; false skip events 0; unmatched truth/predictions 0/2.
- Ad c3ebd664-2589-4e47-a938-4f4c3babecfc [0.000, 29.700) host_read; covered 29.640/29.700s; complete=False; fragments=1; start/end error=0.0/-0.05999999999999872s; matched prediction=0 {'start': 0.0, 'end': 29.64}.
- Ad 64585314-5374-444c-ad6b-f61a4843c061 [766.560, 828.660) produced; covered 60.960/62.100s; complete=False; fragments=2; start/end error=0.0/-30.719999999999914s; matched prediction=1 {'start': 766.56, 'end': 797.94}.
- Ad 239544b9-b1a3-40ea-9a60-6aacf7cb1b36 [828.660, 858.900) produced; covered 28.560/30.240s; complete=False; fragments=1; start/end error=0.0/-1.67999999999995s; matched prediction=3 {'start': 828.66, 'end': 857.22}.
- Ad b3e0fbf1-e074-4fe2-8324-0c434d40ad95 [1337.700, 1397.160) produced; covered 59.340/59.460s; complete=False; fragments=2; start/end error=27.960000000000036/-0.060000000000172804s; matched prediction=5 {'start': 1365.66, 'end': 1397.1}.
- Ad 02cce309-4280-43bd-af3a-3e9891c5f511 [1397.160, 1438.320) produced; covered 41.100/41.160s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=6 {'start': 1397.16, 'end': 1438.26}.
- Ad a9e9a9cc-659b-48ec-9e39-a4bee0979408 [1585.440, 1621.020) produced; covered 35.520/35.580s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=7 {'start': 1585.44, 'end': 1620.96}.
- Unmatched prediction 2: [798.000, 827.580).
- Unmatched prediction 4: [1337.700, 1365.600).

## r006-mick-unplugged-1731755953 (Mick Unplugged)

Duration 2145.959s; residual ads 0.120s; wrongly skipped content 0.000s; false skip events 0; unmatched truth/predictions 0/0.
- Ad 4a0e4a11-a564-4893-8245-9948caa01732 [966.060, 1038.720) produced; covered 72.600/72.660s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=0 {'start': 966.06, 'end': 1038.66}.
- Ad 18e4e81b-d026-40c6-ba2b-dae45a1eecf4 [1368.180, 1442.460) produced; covered 74.220/74.280s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=1 {'start': 1368.18, 'end': 1442.4}.

## r007-up-first-from-npr-1222114325 (Up First from NPR)

Duration 911.543s; residual ads 0.180s; wrongly skipped content 1.560s; false skip events 1; unmatched truth/predictions 0/1.
- Ad 8447f640-10c1-4d72-8df5-b79a24287ddd [56.820, 93.780) produced; covered 36.900/36.960s; complete=False; fragments=1; start/end error=0.0/-0.060000000000002274s; matched prediction=1 {'start': 56.82, 'end': 93.72}.
- Ad 927e8d49-3885-406b-ad9e-fbf1266435e6 [93.780, 123.180) produced; covered 29.340/29.400s; complete=False; fragments=1; start/end error=0.0/-0.060000000000002274s; matched prediction=2 {'start': 93.78, 'end': 123.12}.
- Ad 4c4495f0-7801-4722-b3d5-159d9b6997b9 [844.320, 910.440) produced; covered 66.060/66.120s; complete=False; fragments=1; start/end error=0.0/-0.06000000000005912s; matched prediction=3 {'start': 844.32, 'end': 910.38}.
- Unmatched prediction 0: [49.140, 50.700).

## r008-dateline-nbc-1464919521 (Dateline NBC)

Duration 256.914s; residual ads 0.240s; wrongly skipped content 0.000s; false skip events 0; unmatched truth/predictions 0/0.
- Ad 5599f71a-0705-4d10-b791-cef98fc07919 [0.000, 28.800) produced; covered 28.740/28.800s; complete=False; fragments=1; start/end error=0.0/-0.060000000000002274s; matched prediction=0 {'start': 0.0, 'end': 28.74}.
- Ad 5807edae-faf5-41b9-9fa1-77f6d7003456 [28.800, 79.980) produced; covered 51.060/51.180s; complete=False; fragments=1; start/end error=0.0/-0.12000000000000455s; matched prediction=1 {'start': 28.8, 'end': 79.86}.
- Ad a30add59-3ac4-454c-8e0a-d8aac99b1715 [225.240, 254.040) produced; covered 28.740/28.800s; complete=False; fragments=1; start/end error=0.0/-0.060000000000002274s; matched prediction=2 {'start': 225.24, 'end': 253.98}.

## r012-pod-save-america-1192761536 (Pod Save America)

Duration 4800.072s; residual ads 51.720s; wrongly skipped content 7.020s; false skip events 0; unmatched truth/predictions 1/2.
- Ad 7368a8b8-08af-4544-a0c3-92d58f890425 [0.000, 95.820) produced; covered 95.640/95.820s; complete=False; fragments=2; start/end error=0.0/-34.79999999999999s; matched prediction=0 {'start': 0.0, 'end': 61.02}.
- Ad a92c66ca-73d8-444b-8146-14bac6c95f44 [1089.600, 1224.780) host_read; covered 135.120/135.180s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=2 {'start': 1089.6, 'end': 1224.72}.
- Ad b7e0ee6e-90e0-4c24-b302-8cb33927cc40 [1224.780, 1310.040) host_read; covered 82.440/85.260s; complete=False; fragments=1; start/end error=0.0/-2.8199999999999363s; matched prediction=3 {'start': 1224.78, 'end': 1307.22}.
- Ad 8d0b3375-e1d5-41a6-b15e-f96873493817 [2362.680, 2432.880) produced; covered 70.140/70.200s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=4 {'start': 2362.68, 'end': 2432.82}.
- Ad 9261526c-113c-4463-9aad-1b91ab195b14 [2432.880, 2496.360) produced; covered 44.820/63.480s; complete=False; fragments=2; start/end error=0.0/-23.76000000000022s; matched prediction=5 {'start': 2432.88, 'end': 2472.6}.
- Ad 2493b5e6-5410-46a0-90f1-eac04a13f2ba [2496.360, 2535.120) produced; covered 38.700/38.760s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=7 {'start': 2496.36, 'end': 2535.06}.
- Ad 6ee395a1-1751-4ae4-8197-a22a02d2e145 [3250.560, 3329.880) host_read; covered 79.260/79.320s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=8 {'start': 3250.56, 'end': 3329.82}.
- Ad f0fd630b-10bd-4466-870f-ccdd94a798a7 [3329.880, 3389.160) produced; covered 59.220/59.280s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=9 {'start': 3329.88, 'end': 3389.1}.
- Ad 532a80b0-0eb2-415a-aad6-65986ae439ef [4200.480, 4230.120) produced; covered 0.000/29.640s; complete=False; fragments=0; start/end error=None/Nones; matched prediction=None None.
- Ad 24b95619-f755-4f01-a9c5-92526a3c6c1d [4739.400, 4799.700) produced; covered 60.180/60.300s; complete=False; fragments=1; start/end error=-7.019999999999527/-0.11999999999989086s; matched prediction=10 {'start': 4732.38, 'end': 4799.58}.
- Unmatched prediction 1: [61.140, 95.760).
- Unmatched prediction 6: [2491.200, 2496.300).

## r014-the-dylan-gemelli-podcast-1780873400 (The Dylan Gemelli Podcast)

Duration 1281.149s; residual ads 0.060s; wrongly skipped content 0.000s; false skip events 0; unmatched truth/predictions 0/0.
- Ad c1c21bca-a198-41c6-b56d-2826cee294a9 [12.000, 73.140) host_read; covered 61.080/61.140s; complete=False; fragments=1; start/end error=0.0/-0.060000000000002274s; matched prediction=0 {'start': 12, 'end': 73.08}.

## r019-real-af-with-andy-frisella-1012570406 (REAL AF with Andy Frisella)

Duration 4546.920s; residual ads 0.000s; wrongly skipped content 0.000s; false skip events 0; unmatched truth/predictions 0/0.

## r021-what-happened-to-the-mcstays-6791300569 (What Happened to the McStays?)

Duration 1875.670s; residual ads 4.320s; wrongly skipped content 0.000s; false skip events 0; unmatched truth/predictions 0/1.
- Ad e0e24a46-cc16-429f-9961-b1c897f5c05b [13.800, 45.480) produced; covered 31.620/31.680s; complete=False; fragments=1; start/end error=0.0/-0.05999999999999517s; matched prediction=0 {'start': 13.8, 'end': 45.42}.
- Ad 3e2f5a93-8a2b-44bd-bff5-2776cc0e9ec4 [850.980, 882.480) produced; covered 31.380/31.500s; complete=False; fragments=1; start/end error=0.0/-0.12000000000000455s; matched prediction=1 {'start': 850.98, 'end': 882.36}.
- Ad 2f73b838-d134-4858-85af-6458e1b17ff9 [882.480, 912.240) host_read; covered 29.700/29.760s; complete=False; fragments=1; start/end error=0.0/-0.06000000000005912s; matched prediction=2 {'start': 882.48, 'end': 912.18}.
- Ad 73421262-1287-4e66-8ba9-7de6e62600e8 [912.240, 929.040) produced; covered 16.740/16.800s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=3 {'start': 912.24, 'end': 928.98}.
- Ad 89b57622-ddc9-42e2-9163-d6d06c3d30b5 [1403.220, 1432.620) produced; covered 29.280/29.400s; complete=False; fragments=1; start/end error=0.0/-0.11999999999989086s; matched prediction=4 {'start': 1403.22, 'end': 1432.5}.
- Ad 5f753d3e-eb17-4a84-ab97-58619b6bd6d2 [1432.620, 1475.100) produced; covered 42.240/42.480s; complete=False; fragments=2; start/end error=14.580000000000155/-0.11999999999989086s; matched prediction=6 {'start': 1447.2, 'end': 1474.98}.
- Ad 86f69a36-fab8-462b-bce1-2572a0fac1a4 [1797.120, 1833.900) self_promo; covered 33.240/36.780s; complete=False; fragments=1; start/end error=3.480000000000018/-0.060000000000172804s; matched prediction=7 {'start': 1800.6, 'end': 1833.84}.
- Ad f9b9d1f8-8cf0-4589-a58d-6bf169a92b44 [1833.900, 1864.560) produced; covered 30.600/30.660s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=8 {'start': 1833.9, 'end': 1864.5}.
- Ad ff5b2865-9e2d-417e-9e7b-3aa231193786 [1864.560, 1874.700) self_promo; covered 10.080/10.140s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=9 {'start': 1864.56, 'end': 1874.64}.
- Unmatched prediction 5: [1432.620, 1447.080).

## r024-habits-and-hustle-1451897026 (Habits and Hustle)

Duration 1099.128s; residual ads 35.460s; wrongly skipped content 2.580s; false skip events 1; unmatched truth/predictions 1/1.
- Ad 6934d00b-209c-4afd-a9f7-4ca6e5805dba [5.160, 85.440) host_read; covered 80.220/80.280s; complete=False; fragments=1; start/end error=0.0/-0.060000000000002274s; matched prediction=1 {'start': 5.16, 'end': 85.38}.
- Ad f4b6bbb0-caf6-405f-8ef5-5e9f9cfe37f3 [112.980, 148.380) self_promo; covered 0.000/35.400s; complete=False; fragments=0; start/end error=None/Nones; matched prediction=None None.
- Unmatched prediction 0: [0.000, 2.580).

## r027-mrballen-podcast-strange-dark-mysterious-stories-1608813794 (MrBallen Podcast: Strange, Dark & Mysterious Stories)

Duration 2399.216s; residual ads 57.600s; wrongly skipped content 0.000s; false skip events 0; unmatched truth/predictions 1/0.
- Ad 90f76a03-8185-49fb-9367-886f46955b06 [31.920, 56.760) host_read; covered 22.080/24.840s; complete=False; fragments=1; start/end error=2.759999999999998/1.6200000000000045s; matched prediction=0 {'start': 34.68, 'end': 58.38}.
- Ad 2ef8c152-c7ce-4203-9992-9d98fd4c7baf [56.760, 106.800) host_read; covered 31.800/50.040s; complete=False; fragments=2; start/end error=19.740000000000002/-0.11999999999999034s; matched prediction=1 {'start': 76.5, 'end': 106.68}.
- Ad b58d0acb-2579-4d2d-a8a5-41745e6aeac9 [106.800, 139.860) host_read; covered 33.000/33.060s; complete=False; fragments=1; start/end error=0.0/-0.060000000000002274s; matched prediction=2 {'start': 106.8, 'end': 139.8}.
- Ad 3a4a1639-c16b-4634-b651-f142ae6d3aa0 [802.920, 880.680) host_read; covered 77.700/77.760s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=3 {'start': 802.92, 'end': 880.62}.
- Ad 0d0d99e3-56a1-4d40-abb4-886f915a00bb [880.680, 956.640) host_read; covered 75.840/75.960s; complete=False; fragments=1; start/end error=0.0/-0.12000000000000455s; matched prediction=4 {'start': 880.68, 'end': 956.52}.
- Ad 50f7d68d-1700-469c-8f53-7615d3143af5 [956.640, 984.720) produced; covered 28.020/28.080s; complete=False; fragments=1; start/end error=0.0/-0.06000000000005912s; matched prediction=5 {'start': 956.64, 'end': 984.66}.
- Ad ecd71d7e-d7a9-4e51-a711-72e4e9800b2f [1637.460, 1672.380) produced; covered 34.800/34.920s; complete=False; fragments=1; start/end error=0.0/-0.12000000000011823s; matched prediction=6 {'start': 1637.46, 'end': 1672.26}.
- Ad ad5f3df8-9f04-4544-b736-e418064bd641 [1672.380, 1701.480) produced; covered 29.040/29.100s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=7 {'start': 1672.38, 'end': 1701.42}.
- Ad ef1f2048-da28-4c76-8d3e-87dde6f22faf [2283.540, 2319.480) self_promo; covered 0.000/35.940s; complete=False; fragments=0; start/end error=None/Nones; matched prediction=None None.
- Ad 6bcb4659-27d5-4bce-8990-0ae660652fe9 [2337.480, 2368.860) produced; covered 31.320/31.380s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=8 {'start': 2337.48, 'end': 2368.8}.
- Ad 94742257-1a2a-465e-a15c-4e92652be6d9 [2368.860, 2399.040) produced; covered 30.060/30.180s; complete=False; fragments=1; start/end error=0.0/-0.11999999999989086s; matched prediction=9 {'start': 2368.86, 'end': 2398.92}.

## r030-the-megyn-kelly-show-1532976305 (The Megyn Kelly Show)

Duration 1065.038s; residual ads 0.240s; wrongly skipped content 0.000s; false skip events 0; unmatched truth/predictions 0/0.
- Ad 0a779b65-a12d-4f2a-ae2b-aa84a4ff1857 [0.000, 29.700) produced; covered 29.640/29.700s; complete=False; fragments=1; start/end error=0.0/-0.05999999999999872s; matched prediction=0 {'start': 0.0, 'end': 29.64}.
- Ad e3211662-4d8a-400a-a3f5-1f999cf31728 [86.400, 139.860) produced; covered 53.400/53.460s; complete=False; fragments=1; start/end error=0.0/-0.060000000000002274s; matched prediction=1 {'start': 86.4, 'end': 139.8}.
- Ad cfdb0012-ca88-4774-97e9-f86e0ba5605b [595.740, 653.580) produced; covered 57.780/57.840s; complete=False; fragments=1; start/end error=0.0/-0.06000000000005912s; matched prediction=2 {'start': 595.74, 'end': 653.52}.
- Ad 588c7f40-3664-497d-b93d-212a07399fb5 [1032.480, 1064.640) produced; covered 32.100/32.160s; complete=False; fragments=1; start/end error=0.0/-0.060000000000172804s; matched prediction=3 {'start': 1032.48, 'end': 1064.58}.

## r032-the-bible-in-a-year-with-fr-mike-schmitz-1539568321 (The Bible in a Year (with Fr. Mike Schmitz))

Duration 1760.705s; residual ads 22.740s; wrongly skipped content 13.260s; false skip events 1; unmatched truth/predictions 1/1.
- Ad f5c5776b-5119-40e7-915c-43a198e459a5 [55.380, 78.120) self_promo; covered 0.000/22.740s; complete=False; fragments=0; start/end error=None/Nones; matched prediction=None None.
- Unmatched prediction 0: [10.740, 24.000).

## r033-right-about-now-legendary-business-advice-1346054199 (Right About Now - Legendary Business Advice)

Duration 2148.023s; residual ads 55.620s; wrongly skipped content 0.000s; false skip events 0; unmatched truth/predictions 2/0.
- Ad 8315ef7b-1e12-4e85-b0f4-dd10257b1ce8 [19.020, 39.660) self_promo; covered 0.000/20.640s; complete=False; fragments=0; start/end error=None/Nones; matched prediction=None None.
- Ad e3218a3b-8e99-408e-975f-dcccd1581a98 [365.400, 443.220) produced; covered 77.760/77.820s; complete=False; fragments=1; start/end error=0.0/-0.060000000000002274s; matched prediction=0 {'start': 365.4, 'end': 443.16}.
- Ad e341ea75-c1a0-4f4e-ac54-205b6f1dd8b5 [2079.120, 2113.980) self_promo; covered 0.000/34.860s; complete=False; fragments=0; start/end error=None/Nones; matched prediction=None None.
- Ad 9eeaa5d8-79b9-4d0d-a5c4-bbed03a13734 [2113.980, 2147.040) produced; covered 33.000/33.060s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=1 {'start': 2113.98, 'end': 2146.98}.

## r038-the-jamie-kern-lima-show-1728723635 (The Jamie Kern Lima Show)

Duration 1828.963s; residual ads 38.460s; wrongly skipped content 0.000s; false skip events 0; unmatched truth/predictions 1/0.
- Ad 09181046-3d52-4bee-b817-d5e4c692788d [239.640, 278.100) self_promo; covered 0.000/38.460s; complete=False; fragments=0; start/end error=None/Nones; matched prediction=None None.

## r039-the-meidastouch-podcast-1510240831 (The MeidasTouch Podcast)

Duration 1156.807s; residual ads 21.180s; wrongly skipped content 0.000s; false skip events 0; unmatched truth/predictions 1/0.
- Ad 337d94c2-86a3-4a2c-a176-5a84e576f67c [0.000, 23.100) produced; covered 23.040/23.100s; complete=False; fragments=1; start/end error=0.0/-0.060000000000002274s; matched prediction=0 {'start': 0.0, 'end': 23.04}.
- Ad 87f57c1c-233e-4ba0-b228-986427fe676d [576.840, 659.760) host_read; covered 82.260/82.920s; complete=False; fragments=1; start/end error=0.6000000000000227/-0.05999999999994543s; matched prediction=1 {'start': 577.44, 'end': 659.7}.
- Ad 6afeaa61-a992-4976-84ca-3281ac067818 [1122.660, 1143.120) self_promo; covered 0.000/20.460s; complete=False; fragments=0; start/end error=None/Nones; matched prediction=None None.

## r041-my-favorite-murder-with-karen-kilgariff-and-geor-1074507850 (My Favorite Murder with Karen Kilgariff and Georgia Hardstark)

Duration 1948.891s; residual ads 1.380s; wrongly skipped content 0.000s; false skip events 0; unmatched truth/predictions 0/1.
- Ad 6a64b509-45c6-4e03-b015-49327bac03be [0.000, 36.000) produced; covered 35.880/36.000s; complete=False; fragments=1; start/end error=0.0/-0.11999999999999744s; matched prediction=0 {'start': 0.0, 'end': 35.88}.
- Ad c4e94bb6-c1a0-4ada-a995-c6fc57bfc45e [36.000, 66.000) produced; covered 29.940/30.000s; complete=False; fragments=1; start/end error=0.0/-0.060000000000002274s; matched prediction=1 {'start': 36, 'end': 65.94}.
- Ad 4c01938e-cdb7-44cf-9e22-4301ec80444b [66.000, 96.360) produced; covered 30.240/30.360s; complete=False; fragments=2; start/end error=0.0/-9.120000000000005s; matched prediction=2 {'start': 66, 'end': 87.24}.
- Ad 58251bd6-62d6-41cd-b88e-c06b842ad1d4 [581.400, 612.180) produced; covered 30.660/30.780s; complete=False; fragments=1; start/end error=0.0/-0.12000000000000455s; matched prediction=4 {'start': 581.4, 'end': 612.06}.
- Ad 4c433325-36ae-42e5-b4af-08831c7ad93d [612.180, 676.320) produced; covered 64.080/64.140s; complete=False; fragments=1; start/end error=0.0/-0.06000000000005912s; matched prediction=5 {'start': 612.18, 'end': 676.26}.
- Ad c9a41181-a7ae-488a-8000-9f45451226e8 [1132.440, 1163.640) produced; covered 30.660/31.200s; complete=False; fragments=1; start/end error=0.0/-0.540000000000191s; matched prediction=6 {'start': 1132.44, 'end': 1163.1}.
- Ad 8405e899-0490-4cd8-b392-8590d7884839 [1163.640, 1227.180) produced; covered 63.420/63.540s; complete=False; fragments=1; start/end error=0.0/-0.12000000000011823s; matched prediction=7 {'start': 1163.64, 'end': 1227.06}.
- Ad 7cf2437a-a929-46bb-afad-54220d35ec9f [1859.220, 1888.620) produced; covered 29.280/29.400s; complete=False; fragments=1; start/end error=0.0/-0.11999999999989086s; matched prediction=8 {'start': 1859.22, 'end': 1888.5}.
- Ad 17d75d22-dbc0-4a80-b557-e04b35651637 [1888.620, 1918.320) produced; covered 29.640/29.700s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=9 {'start': 1888.62, 'end': 1918.26}.
- Ad 5c14ea14-e4c5-4c6c-bc55-dfcd43c0b865 [1918.320, 1947.540) produced; covered 29.160/29.220s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=10 {'start': 1918.32, 'end': 1947.48}.
- Unmatched prediction 3: [87.300, 96.300).

## r042-the-level-up-podcast-w-paul-alex-1733135157 (The Level Up Podcast w/ Paul Alex)

Duration 173.856s; residual ads 0.000s; wrongly skipped content 0.000s; false skip events 0; unmatched truth/predictions 0/0.

## r043-on-the-line-with-jim-pyne-6794668286 (On The Line with Jim Pyne)

Duration 2279.419s; residual ads 0.060s; wrongly skipped content 0.000s; false skip events 0; unmatched truth/predictions 0/0.
- Ad 26edec3d-1adc-4539-8fe2-05dc57f98c17 [3.720, 8.820) host_read; covered 5.040/5.100s; complete=False; fragments=1; start/end error=0.0/-0.0600000000000005s; matched prediction=0 {'start': 3.72, 'end': 8.76}.

## r046-tony-mantor-why-not-me-1688757384 (Tony Mantor: Why Not Me ?)

Duration 2240.000s; residual ads 59.280s; wrongly skipped content 0.000s; false skip events 0; unmatched truth/predictions 1/2.
- Ad df368693-5253-4356-9643-0cb8cc62fb2b [0.000, 29.160) produced; covered 29.100/29.160s; complete=False; fragments=1; start/end error=0.0/-0.05999999999999872s; matched prediction=0 {'start': 0.0, 'end': 29.1}.
- Ad 0c4144ab-99b2-4c3b-a2fe-c174b18aecf1 [29.160, 59.760) produced; covered 30.540/30.600s; complete=False; fragments=1; start/end error=0.0/-0.05999999999999517s; matched prediction=1 {'start': 29.16, 'end': 59.7}.
- Ad 6b886e30-a3ba-424a-aecf-db274da0489d [59.760, 90.000) produced; covered 30.120/30.240s; complete=False; fragments=2; start/end error=0.0/-8.939999999999998s; matched prediction=2 {'start': 59.76, 'end': 81.06}.
- Ad 4873faf5-f44a-4c1a-9577-100ef0108cab [90.000, 117.240) produced; covered 21.060/27.240s; complete=False; fragments=1; start/end error=6.1200000000000045/-0.05999999999998806s; matched prediction=4 {'start': 96.12, 'end': 117.18}.
- Ad 9e3bfa9c-a374-4b7b-aadd-1c5e1097675c [962.280, 1026.180) produced; covered 63.780/63.900s; complete=False; fragments=2; start/end error=3.8999999999999773/-0.060000000000172804s; matched prediction=6 {'start': 966.18, 'end': 1026.12}.
- Ad 176fe819-de26-4064-b9b1-e8463716c4d1 [1026.180, 1078.500) produced; covered 0.000/52.320s; complete=False; fragments=0; start/end error=None/Nones; matched prediction=None None.
- Ad 54f4f3cb-a2f9-4bb0-ad34-15e0dd2797d3 [1078.500, 1110.000) produced; covered 31.440/31.500s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=7 {'start': 1078.5, 'end': 1109.94}.
- Ad c62f7f90-67df-45b6-8609-2fab2b168eb4 [1110.000, 1139.580) produced; covered 29.520/29.580s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=8 {'start': 1110, 'end': 1139.52}.
- Ad 11034589-92fa-48b9-a188-4ead328c9c2b [2089.500, 2123.040) produced; covered 33.420/33.540s; complete=False; fragments=1; start/end error=0.0/-0.11999999999989086s; matched prediction=9 {'start': 2089.5, 'end': 2122.92}.
- Ad 7820c8f4-39e2-40ee-bc6b-b01732b9ae3a [2123.040, 2151.000) produced; covered 27.900/27.960s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=10 {'start': 2123.04, 'end': 2150.94}.
- Ad 3722fd6f-55ed-49ae-88c7-22d9fa1fb214 [2151.000, 2212.680) produced; covered 61.620/61.680s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=11 {'start': 2151, 'end': 2212.62}.
- Ad ceb2890c-af9b-4022-bb99-d177650e26fc [2212.680, 2239.560) produced; covered 26.820/26.880s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=12 {'start': 2212.68, 'end': 2239.5}.
- Unmatched prediction 3: [81.120, 89.940).
- Unmatched prediction 5: [962.280, 966.120).

## r047-conan-obrien-needs-a-friend-1438054347 (Conan O’Brien Needs A Friend)

Duration 4449.593s; residual ads 27.600s; wrongly skipped content 71.340s; false skip events 1; unmatched truth/predictions 1/2.
- Ad 001cc384-136d-4bae-81bc-6c9f302936aa [0.000, 36.540) host_read; covered 36.480/36.540s; complete=False; fragments=1; start/end error=0.0/-0.060000000000002274s; matched prediction=0 {'start': 0.0, 'end': 36.48}.
- Ad 33931720-b9a6-4a9a-a0b9-da38dac8d15a [36.540, 82.740) host_read; covered 46.080/46.200s; complete=False; fragments=1; start/end error=0.0/-0.11999999999999034s; matched prediction=1 {'start': 36.54, 'end': 82.62}.
- Ad a15f5547-707b-4d28-a819-1963d2778c06 [1312.320, 1355.100) host_read; covered 42.660/42.780s; complete=False; fragments=2; start/end error=10.920000000000073/-0.11999999999989086s; matched prediction=3 {'start': 1323.24, 'end': 1354.98}.
- Ad afd03e3a-984e-4fba-aacc-d6bf8f962ab2 [1355.100, 1381.680) produced; covered 26.520/26.580s; complete=False; fragments=1; start/end error=0.0/-0.060000000000172804s; matched prediction=4 {'start': 1355.1, 'end': 1381.62}.
- Ad 4f61e131-bfe9-464f-852c-2b719977dd33 [1381.680, 1418.580) host_read; covered 36.840/36.900s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=5 {'start': 1381.68, 'end': 1418.52}.
- Ad 4d64d8d4-eaf7-4b3c-8f89-e7d53200d950 [3240.060, 3287.520) host_read; covered 47.340/47.460s; complete=False; fragments=1; start/end error=0.0/-0.11999999999989086s; matched prediction=6 {'start': 3240.06, 'end': 3287.4}.
- Ad 79f70f0f-204e-4e72-80c6-362929c57e81 [3287.520, 3324.960) host_read; covered 37.380/37.440s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=7 {'start': 3287.52, 'end': 3324.9}.
- Ad f8f68843-461e-4a76-96f3-7be7a3f29bd4 [4346.820, 4373.700) self_promo; covered 0.000/26.880s; complete=False; fragments=0; start/end error=None/Nones; matched prediction=None None.
- Ad 6df907d2-02c2-4768-8580-2d56c436d3ce [4379.760, 4419.120) host_read; covered 39.300/39.360s; complete=False; fragments=1; start/end error=0.0/-0.05999999999949068s; matched prediction=9 {'start': 4379.76, 'end': 4419.06}.
- Ad 9a9fd38e-4249-4d61-8429-860316cf851b [4419.120, 4449.300) produced; covered 30.120/30.180s; complete=False; fragments=1; start/end error=0.0/-0.06000000000040018s; matched prediction=10 {'start': 4419.12, 'end': 4449.24}.
- Unmatched prediction 2: [1312.320, 1323.240).
- Unmatched prediction 8: [3324.960, 3396.300).

## r049-dateline-originals-1721921086 (Dateline Originals)

Duration 2351.360s; residual ads 0.840s; wrongly skipped content 0.000s; false skip events 0; unmatched truth/predictions 0/0.
- Ad 1d7c0f4c-3bb7-4778-8de0-db24afc4f718 [0.000, 30.000) produced; covered 29.940/30.000s; complete=False; fragments=1; start/end error=0.0/-0.05999999999999872s; matched prediction=0 {'start': 0.0, 'end': 29.94}.
- Ad f42054fa-6c3b-47d0-a075-d22804f2417b [30.000, 60.120) produced; covered 30.060/30.120s; complete=False; fragments=1; start/end error=0.0/-0.05999999999999517s; matched prediction=1 {'start': 30, 'end': 60.06}.
- Ad 0f381cad-10f1-44c5-a37c-a770d89ab362 [568.680, 602.280) produced; covered 33.480/33.600s; complete=False; fragments=1; start/end error=0.0/-0.12000000000000455s; matched prediction=2 {'start': 568.68, 'end': 602.16}.
- Ad e4fa22d2-d764-4e7e-8627-de93fb8710a8 [602.280, 634.440) produced; covered 32.040/32.160s; complete=False; fragments=1; start/end error=0.0/-0.12000000000000455s; matched prediction=3 {'start': 602.28, 'end': 634.32}.
- Ad 0bf1aea6-1051-495b-ba86-ecd4aecc52f2 [634.440, 668.040) produced; covered 33.420/33.600s; complete=False; fragments=1; start/end error=0.0/-0.17999999999994998s; matched prediction=4 {'start': 634.44, 'end': 667.86}.
- Ad c59ba1fe-b9ea-4507-bc9c-0946f7e5b7bf [1327.080, 1362.420) produced; covered 35.220/35.340s; complete=False; fragments=1; start/end error=0.0/-0.12000000000011823s; matched prediction=5 {'start': 1327.08, 'end': 1362.3}.
- Ad 78c1ce68-8122-4283-af65-f19014df1006 [1362.420, 1376.820) produced; covered 14.340/14.400s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=6 {'start': 1362.42, 'end': 1376.76}.
- Ad 2995129d-2fe5-44ef-89df-382dd91f2478 [1376.820, 1404.960) produced; covered 28.080/28.140s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=7 {'start': 1376.82, 'end': 1404.9}.
- Ad 89c5727f-c6c5-4f04-8f0c-5830a557090c [2320.440, 2351.220) produced; covered 30.720/30.780s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=8 {'start': 2320.44, 'end': 2351.16}.

## r054-love-trapped-1878220033 (Love Trapped)

Duration 1330.965s; residual ads 22.980s; wrongly skipped content 0.000s; false skip events 0; unmatched truth/predictions 2/0.
- Ad aa6accb1-00f8-4db5-8b82-c5e9149301b7 [1185.300, 1203.960) self_promo; covered 0.000/18.660s; complete=False; fragments=0; start/end error=None/Nones; matched prediction=None None.
- Ad ed41ed46-6e20-4bfe-bec4-82619c63f259 [1203.960, 1236.600) produced; covered 32.580/32.640s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=0 {'start': 1203.96, 'end': 1236.54}.
- Ad 0075f61f-95a3-4bf6-baf1-7ef27eff0992 [1236.600, 1265.640) produced; covered 28.980/29.040s; complete=False; fragments=1; start/end error=0.0/-0.060000000000172804s; matched prediction=1 {'start': 1236.6, 'end': 1265.58}.
- Ad 18bc3d8e-3194-4202-96d7-1c0c25d20a16 [1265.640, 1295.760) produced; covered 30.000/30.120s; complete=False; fragments=1; start/end error=0.0/-0.11999999999989086s; matched prediction=2 {'start': 1265.64, 'end': 1295.64}.
- Ad 8fc3e99e-b3df-4baf-a4e7-b4f2498b2a78 [1295.760, 1326.060) produced; covered 30.240/30.300s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=3 {'start': 1295.76, 'end': 1326}.
- Ad 90cab6e2-3f52-47cc-a6ca-0eecf02f3dad [1326.060, 1330.080) network_promo; covered 0.000/4.020s; complete=False; fragments=0; start/end error=None/Nones; matched prediction=None None.

## r057-notes-from-the-edge-1896943121 (Notes from the Edge)

Duration 1939.905s; residual ads 0.060s; wrongly skipped content 0.000s; false skip events 0; unmatched truth/predictions 0/0.
- Ad fa8e704b-8f4c-4e5c-a3ca-b0527560f0f7 [1280.820, 1341.900) produced; covered 61.020/61.080s; complete=False; fragments=1; start/end error=0.0/-0.060000000000172804s; matched prediction=0 {'start': 1280.82, 'end': 1341.84}.

## r059-snapped-women-who-murder-1145089790 (Snapped: Women Who Murder)

Duration 2526.119s; residual ads 0.000s; wrongly skipped content 0.000s; false skip events 0; unmatched truth/predictions 0/0.

## r063-the-code-to-winning-1743122445 (The Code To Winning)

Duration 2988.199s; residual ads 0.000s; wrongly skipped content 0.000s; false skip events 0; unmatched truth/predictions 0/0.

## r068-npr-news-now-121493675 (NPR News Now)

Duration 323.683s; residual ads 19.320s; wrongly skipped content 0.000s; false skip events 0; unmatched truth/predictions 1/0.
- Ad 8cea6311-e5c1-4497-a43e-96c4c9215c71 [0.000, 24.900) produced; covered 24.840/24.900s; complete=False; fragments=1; start/end error=0.0/-0.05999999999999872s; matched prediction=0 {'start': 0.0, 'end': 24.84}.
- Ad 6d932dd3-d71e-4991-9946-80574106f4a7 [303.900, 323.160) self_promo; covered 0.000/19.260s; complete=False; fragments=0; start/end error=None/Nones; matched prediction=None None.

## r069-wait-wait-don-t-tell-me-121493804 (Wait Wait... Don't Tell Me!)

Duration 3153.868s; residual ads 0.540s; wrongly skipped content 0.000s; false skip events 0; unmatched truth/predictions 0/0.
- Ad 15054ae9-ddf0-4a62-917b-272940071ec3 [0.000, 18.060) produced; covered 18.000/18.060s; complete=False; fragments=1; start/end error=0.0/-0.05999999999999872s; matched prediction=0 {'start': 0.0, 'end': 18}.
- Ad 0ada9843-5c28-42a1-ad03-d2a4a761e0b0 [731.460, 761.400) produced; covered 29.880/29.940s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=1 {'start': 731.46, 'end': 761.34}.
- Ad cb81e1b6-2d03-4527-9de7-3a6f283aa6ab [761.400, 802.680) produced; covered 41.220/41.280s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=2 {'start': 761.4, 'end': 802.62}.
- Ad 8de0fd60-5565-4e1b-ab42-c8ed4b1c9ef4 [802.680, 818.100) produced; covered 15.360/15.420s; complete=False; fragments=1; start/end error=0.0/-0.06000000000005912s; matched prediction=3 {'start': 802.68, 'end': 818.04}.
- Ad bd7f8f4b-9b2a-4520-98a1-fe44bcec9c96 [1887.420, 1915.020) produced; covered 27.540/27.600s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=4 {'start': 1887.42, 'end': 1914.96}.
- Ad 76a3ee1b-9a39-4cd4-a4c5-0dbe863d2b57 [1915.020, 1956.120) produced; covered 41.040/41.100s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=5 {'start': 1915.02, 'end': 1956.06}.
- Ad 47703234-a3d7-4d8c-9c8a-f45f99784ae7 [2379.720, 2411.040) produced; covered 31.260/31.320s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=6 {'start': 2379.72, 'end': 2410.98}.
- Ad 2075e0e3-26f3-4780-a048-1433d9dcf1a9 [2411.040, 2452.140) produced; covered 41.040/41.100s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=7 {'start': 2411.04, 'end': 2452.08}.
- Ad 40859937-d444-4867-b671-d8d9a72cd209 [3089.940, 3152.820) produced; covered 62.820/62.880s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=8 {'start': 3089.94, 'end': 3152.76}.

## r072-3-takeaways-1526080983 (3 Takeaways™)

Duration 1360.457s; residual ads 26.880s; wrongly skipped content 0.000s; false skip events 0; unmatched truth/predictions 1/0.
- Ad 4fa72f17-b3bc-4885-a4ea-54d0ae5ae1cc [1321.440, 1348.320) self_promo; covered 0.000/26.880s; complete=False; fragments=0; start/end error=None/Nones; matched prediction=None None.

## r076-live-free-with-josh-howerton-1669321198 (Live Free with Josh Howerton)

Duration 5889.280s; residual ads 50.760s; wrongly skipped content 49.500s; false skip events 1; unmatched truth/predictions 1/1.
- Ad e9710720-9103-4bd5-8c2c-a946cd15d80a [3241.980, 3292.740) self_promo; covered 0.000/50.760s; complete=False; fragments=0; start/end error=None/Nones; matched prediction=None None.
- Unmatched prediction 0: [18.960, 68.460).

## r077-rotten-mango-1517954480 (Rotten Mango)

Duration 2976.314s; residual ads 4.920s; wrongly skipped content 0.000s; false skip events 0; unmatched truth/predictions 0/0.
- Ad cac455d4-b4db-4fab-8df8-252505bbeaab [0.000, 24.720) host_read; covered 24.660/24.720s; complete=False; fragments=1; start/end error=0.0/-0.05999999999999872s; matched prediction=0 {'start': 0.0, 'end': 24.66}.
- Ad 76c15a71-552e-433c-89a9-fa80867c5c71 [24.720, 62.940) host_read; covered 38.160/38.220s; complete=False; fragments=1; start/end error=0.0/-0.05999999999999517s; matched prediction=1 {'start': 24.72, 'end': 62.88}.
- Ad 2e3c73ae-bc6a-4e0a-a90b-04efcacc372b [62.940, 83.100) host_read; covered 20.100/20.160s; complete=False; fragments=1; start/end error=0.0/-0.05999999999998806s; matched prediction=2 {'start': 62.94, 'end': 83.04}.
- Ad 5894e2fa-007b-4dac-8dca-5cc5e07a79af [1258.020, 1295.640) host_read; covered 34.440/37.620s; complete=False; fragments=1; start/end error=3.1200000000001182/-0.060000000000172804s; matched prediction=3 {'start': 1261.14, 'end': 1295.58}.
- Ad 756eb7f9-8f53-450c-be93-e0112b551a41 [1295.640, 1324.200) host_read; covered 28.500/28.560s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=4 {'start': 1295.64, 'end': 1324.14}.
- Ad db3971a2-3d3d-444e-bf85-94b1da4ed080 [1324.200, 1343.580) host_read; covered 19.320/19.380s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=5 {'start': 1324.2, 'end': 1343.52}.
- Ad 90c43971-2d46-4a8e-9453-2a78a6fc4f44 [2046.060, 2110.440) host_read; covered 64.320/64.380s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=6 {'start': 2046.06, 'end': 2110.38}.
- Ad 0306192f-5ba4-49fe-95fc-0e52813c2b12 [2110.440, 2129.760) host_read; covered 19.260/19.320s; complete=False; fragments=1; start/end error=0.0/-0.06000000000040018s; matched prediction=7 {'start': 2110.44, 'end': 2129.7}.
- Ad c8664fc6-6110-4bcf-8d81-aa279e13fbd1 [2129.760, 2158.200) produced; covered 28.380/28.440s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=8 {'start': 2129.76, 'end': 2158.14}.
- Ad 12ba3a67-4b53-4389-8d73-e5797d6b7097 [2158.200, 2190.120) produced; covered 30.840/31.920s; complete=False; fragments=1; start/end error=0.0/-1.0799999999999272s; matched prediction=9 {'start': 2158.2, 'end': 2189.04}.
- Ad 2c91f3c9-48f0-40a3-a583-ca4c7ccc9fbd [2915.400, 2946.000) produced; covered 30.540/30.600s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=10 {'start': 2915.4, 'end': 2945.94}.
- Ad 38a2d318-4b71-4344-a8a8-5eaef3e45eb9 [2946.000, 2976.180) produced; covered 30.060/30.180s; complete=False; fragments=1; start/end error=0.0/-0.11999999999989086s; matched prediction=11 {'start': 2946, 'end': 2976.06}.

## r097-fresh-air-214089682 (Fresh Air)

Duration 3231.869s; residual ads 0.840s; wrongly skipped content 0.000s; false skip events 0; unmatched truth/predictions 0/0.
- Ad b68fddad-79b1-429c-952f-dca04c58d186 [0.000, 14.760) produced; covered 14.640/14.760s; complete=False; fragments=1; start/end error=0.0/-0.11999999999999922s; matched prediction=0 {'start': 0.0, 'end': 14.64}.
- Ad d0ff4684-5bb7-47d6-b55b-bc443d1688c7 [66.480, 93.060) produced; covered 26.520/26.580s; complete=False; fragments=1; start/end error=0.0/-0.060000000000002274s; matched prediction=1 {'start': 66.48, 'end': 93}.
- Ad 0a930ebf-251f-495f-99f6-d4368f7bfc8e [93.060, 122.280) produced; covered 29.160/29.220s; complete=False; fragments=1; start/end error=0.0/-0.060000000000002274s; matched prediction=2 {'start': 93.06, 'end': 122.22}.
- Ad d11d71d8-f561-406b-9e1a-f1c5e9883330 [122.280, 156.240) produced; covered 33.840/33.960s; complete=False; fragments=1; start/end error=0.0/-0.12000000000000455s; matched prediction=3 {'start': 122.28, 'end': 156.12}.
- Ad 758b0bc0-9772-4a78-854d-5c59afb396bb [853.380, 887.940) produced; covered 34.500/34.560s; complete=False; fragments=1; start/end error=0.0/-0.06000000000005912s; matched prediction=4 {'start': 853.38, 'end': 887.88}.
- Ad 37aaff1f-042c-4c03-857d-8363dfa1c2f6 [887.940, 918.120) produced; covered 30.120/30.180s; complete=False; fragments=1; start/end error=0.0/-0.06000000000005912s; matched prediction=5 {'start': 887.94, 'end': 918.06}.
- Ad d2196891-8ef8-4dc0-bcd0-3d438004ab77 [2007.840, 2035.080) produced; covered 27.180/27.240s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=6 {'start': 2007.84, 'end': 2035.02}.
- Ad 19b8677c-9bba-4c55-9c2c-1a10a884f7da [2035.080, 2065.620) produced; covered 30.480/30.540s; complete=False; fragments=1; start/end error=0.0/-0.06006249999973079s; matched prediction=7 {'start': 2035.08, 'end': 2065.5599375}.
- Ad 64da2c1f-213c-4247-971d-66b602bf4557 [2065.620, 2080.920) produced; covered 15.240/15.300s; complete=False; fragments=1; start/end error=0.0/-0.06006250000018554s; matched prediction=8 {'start': 2065.62, 'end': 2080.8599375}.
- Ad 850fbdd7-1942-48f8-9192-2ef0ba9c4dc7 [3175.740, 3202.320) produced; covered 26.460/26.580s; complete=False; fragments=1; start/end error=0.0/-0.12000000000034561s; matched prediction=9 {'start': 3175.74, 'end': 3202.2}.
- Ad 5dfe04f5-e99d-407c-9f32-37e8a05265dd [3202.320, 3231.240) produced; covered 28.860/28.920s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=10 {'start': 3202.32, 'end': 3231.18}.

## r100-modern-wisdom-1347973549 (Modern Wisdom)

Duration 7563.180s; residual ads 8.220s; wrongly skipped content 0.000s; false skip events 0; unmatched truth/predictions 0/0.
- Ad 80a1d1a4-0445-4c33-a9ad-c8993c723c01 [1184.760, 1239.840) host_read; covered 55.020/55.080s; complete=False; fragments=1; start/end error=0.0/-0.05999999999994543s; matched prediction=0 {'start': 1184.76, 'end': 1239.78}.
- Ad 4dd31b35-ce96-4ce4-a7cc-cd46dde0795d [2085.420, 2151.540) host_read; covered 66.000/66.120s; complete=False; fragments=1; start/end error=0.0/-0.11999999999989086s; matched prediction=1 {'start': 2085.42, 'end': 2151.42}.
- Ad 309140ed-ff9d-4113-a6cc-dc1b8220f255 [3223.500, 3282.540) host_read; covered 51.120/59.040s; complete=False; fragments=1; start/end error=7.860000000000127/-0.05999999999994543s; matched prediction=2 {'start': 3231.36, 'end': 3282.48}.
- Ad c8dbe398-445a-4216-8aaf-140a19a37004 [4110.660, 4168.620) host_read; covered 57.900/57.960s; complete=False; fragments=1; start/end error=0.0/-0.05999999999949068s; matched prediction=3 {'start': 4110.66, 'end': 4168.56}.
- Ad 3dcdf568-0605-4b43-8f60-ca0062fa5d13 [7532.700, 7562.700) produced; covered 29.940/30.000s; complete=False; fragments=1; start/end error=0.0/-0.05999999999949068s; matched prediction=4 {'start': 7532.7, 'end': 7562.64}.

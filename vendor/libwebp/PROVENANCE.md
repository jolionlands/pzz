# libwebp (decoder only)

- Upstream: https://chromium.googlesource.com/webm/libwebp
- Tag: v1.6.0 (tag object b7e29b9d75bd31422b00c2a446d49d7af06c328d), commit 4fa21912338357f89e4fd51cf2368325b59e9bd9
- Licence: BSD-3-Clause (`COPYING`), with Google's patent grant (`PATENTS`).
- Copied: `src/dec`, `src/utils`, `src/demux`, `src/webp`, and `src/dsp` without the encoder-only
  files (`enc*`, `lossless_enc*`, `cost*`, `ssim*`). The automake files are left out. Nothing is edited.

Every file is byte-identical to upstream. Check a file with `git hash-object <file>`
against `git -C <libwebp clone> ls-tree -r 4fa21912338357f89e4fd51cf2368325b59e9bd9 -- <path>`. The blob ids:

```
d90bfd2be06144711ad6be3075d82b87fbdc5b25  src/dec/alpha_dec.c
49150318fb7ec67af4a187b2115948ed5f6a570c  src/dec/alphai_dec.h
290f7ab3b56c5f26a649f11a0aee76e3762a2328  src/dec/buffer_dec.c
4a581cb365bb7f72bbb19f61eb347ec6bfa979f1  src/dec/common_dec.h
878077223855c1645015db558692d737245d3feb  src/dec/frame_dec.c
cf8a33a495d813aeb880cc8b4bcff17191efbd6e  src/dec/idec_dec.c
b6e720ede61e66a549e5f40284c02350453c9b39  src/dec/io_dec.c
977bec56cdb05e3477572944df98bec3cc34dbdf  src/dec/quant_dec.c
a3b00ef7b9d7317fede6a28a08122e0bad0f21bc  src/dec/tree_dec.c
b1df3a0af0bedff75695c57a3a75e739ce2d20eb  src/dec/vp8_dec.c
eb292b14b841f2173571b50a02f251012a1b8f92  src/dec/vp8_dec.h
6d4c092bcc5378997698150edec3e6b959adc8bb  src/dec/vp8i_dec.h
cf8cd82ccb94029c439f4c1a90df68b391038e2e  src/dec/vp8l_dec.c
4e2eadb3e46952f35508832efc79f305859d1180  src/dec/vp8li_dec.h
5e7c23feb278836d01fa44b07632ded0e1a99b58  src/dec/webp_dec.c
1929796483e3743ae7734477340740cc9ba9298c  src/dec/webpi_dec.h
f046f506ec71026f11f83a718f5765d28480adad  src/demux/anim_decode.c
7d4e23e2d1c01f38d376e5d4de2fd2ccd95046e3  src/demux/demux.c
4da2e40adc705e1c4eed7bdcd1dd7bbe19fbfa54  src/demux/libwebpdemux.pc.in
8ae9feabdd6f0c1ebe45ad06c4e14589c89fced7  src/demux/libwebpdemux.rc
4927e73e81bf5658c734d1f03ce8c36d8efb10f9  src/dsp/alpha_processing.c
0090e87cd1f603c381dd771732a51df71f3aa913  src/dsp/alpha_processing_mips_dsp_r2.c
6716fb77f0d875c4e477292929ac0e796df1ec68  src/dsp/alpha_processing_neon.c
1a6bfcb917bc74a4bddf72a4e96c65242971f448  src/dsp/alpha_processing_sse2.c
ed95ea4ef641827f2eb10d7fc708c4cd0a85319d  src/dsp/alpha_processing_sse41.c
e9f1ebff44f912d587e0866da312b184c3433dbd  src/dsp/common_sse2.h
2f173c024a9c0f066b3cf247f083a0978a147d1a  src/dsp/common_sse41.h
816892fbc8a5550c4deecebcc2178e7d5b368680  src/dsp/cpu.c
7f87d7daaa985ace8e524605dfa6de2c6b050aad  src/dsp/cpu.h
4f38309980ceb50ed4a5462cbe590db3378bd803  src/dsp/dec.c
4c816ddbd4c4e18cea750f1aad4baac77a631156  src/dsp/dec_clip_tables.c
89fe900992e911e0f25d12c9d03b6a8b57e8243c  src/dsp/dec_mips32.c
03b5f122b600dfdbf8057ccf1f84ae7bdaa27342  src/dsp/dec_mips_dsp_r2.c
422b3632280b75fcfceef52988ef3e310355cd49  src/dsp/dec_msa.c
f150692a4b1767f33e23de437bfb76ebebac187b  src/dsp/dec_neon.c
d5f273e33e87e5bd4a751b344c618f6146d58838  src/dsp/dec_sse2.c
4f514b9b382f584732cb913f2c6e85ba8a459dd9  src/dsp/dec_sse41.c
1b37ef4b90856b1faffe108ad72844dd431c6b3c  src/dsp/dsp.h
38da5252df3ad21823c901bc018241748d6dbca1  src/dsp/filters.c
c62bb872dc8926eecf4e3e0ca5cc1608a09c4879  src/dsp/filters_mips_dsp_r2.c
ae3d3699c7ac096410f60c4fed5c6d80a4b813ea  src/dsp/filters_msa.c
4df10172604d142a0cdace55344d6d5fb43d94ca  src/dsp/filters_neon.c
b9a7aefdd96d3ef240512d11d06dfc99da582872  src/dsp/filters_sse2.c
dc866049e8310242e10e130b1d601dbc77286472  src/dsp/lossless_avx2.c
1a3d800c3fbc338ae4d06ef5ea5794d4818f2876  src/dsp/lossless.c
c856679d1ebfe256b4fc5bd6fe78118bb4512b32  src/dsp/lossless_common.h
c66ec5da640ecece261dfe870d74789018a6466a  src/dsp/lossless.h
4b4f056417a384751e726c1cc485c3773695c8f2  src/dsp/lossless_mips_dsp_r2.c
0f8ef4107e2290b41669b26ee45ea7ce21572e0d  src/dsp/lossless_msa.c
0a85edd4b812b15307dca4d978de7c6121d89b38  src/dsp/lossless_neon.c
3c6608be077dac60012ef98f4689ef1695d778fc  src/dsp/lossless_sse2.c
598e6794103f5dc122d7d54fec3543ead64872d8  src/dsp/lossless_sse41.c
e810d3d382445cf51905b3b3e4b90b91f20387d9  src/dsp/mips_macro.h
90adbbc3197ec64d099c5fa6def08b749449aeac  src/dsp/msa_macro.h
14acb4044ba6309871a75ef38788a4180d67d705  src/dsp/neon.h
dcbc11c77c59758a8e0ffb0993376aaf0b9f2e55  src/dsp/quant.h
eafccd442f2544af78e06ca480842f34ce1fb1aa  src/dsp/rescaler.c
b5168caa179cd272f16983862198c15218fb9d6f  src/dsp/rescaler_mips32.c
419b741fa514fde1dd5d4ec4ccdf5fad4d73a843  src/dsp/rescaler_mips_dsp_r2.c
954d0fdfc3fafb513419464bb6c2ab6ed893983e  src/dsp/rescaler_msa.c
ab4ddc0090adb7b76dc384d1f0eba082d4e9fa60  src/dsp/rescaler_neon.c
be5508ca1f9621a75798e741f503b325160d6916  src/dsp/rescaler_sse2.c
c57f66c3553f030f295e93e40a1cf0984e5d8226  src/dsp/upsampling.c
cbe8e71d40b5837d7c80ca78456a3f460536a442  src/dsp/upsampling_mips_dsp_r2.c
72a526bc17d18c6e48409f73183822c89fbe9e11  src/dsp/upsampling_msa.c
2bd3e931e8f9effefb0b46eaa0248ed7f4565a56  src/dsp/upsampling_neon.c
0eecb11c5a4862828d29cb41bdefe0f5cc78dd2c  src/dsp/upsampling_sse2.c
cac9567aac5a63c790ebe0b0c24711fec4262ebf  src/dsp/upsampling_sse41.c
62f1ecc1567d049311f4ad11c352e4e1a3a43229  src/dsp/yuv.c
6f218cf7e07f1d215e5b01e3e9dd024e24bb095f  src/dsp/yuv.h
1f6348586a0513e3dcb99a9ea78dfe002a8cd1ed  src/dsp/yuv_mips32.c
816340fe0b9556f5dbe9187a13909a32dcf24315  src/dsp/yuv_mips_dsp_r2.c
44745cf786730eb9f7066c541ee34c6a975824b6  src/dsp/yuv_neon.c
f1abf217afcb50b834ea58ebd4d9f23756bb95f1  src/dsp/yuv_sse2.c
e1b808464892992c621244e119d423eb1fc18326  src/dsp/yuv_sse41.c
8179c2fa5d92139c50b0f8e215bebd026bd2c568  src/utils/bit_reader_inl_utils.h
5e3a8b37efda06ae3b8d912a0d0b7b26b4702e08  src/utils/bit_reader_utils.c
ddce8606459de5ab5296886ce49d603cd4a8be72  src/utils/bit_reader_utils.h
12cee6e8d067750894681d9bae676640ee37221e  src/utils/bit_writer_utils.c
48a7bdbfcecc15671799b482d26e79b4deebd9e2  src/utils/bit_writer_utils.h
cd8be1f73a84ea6868f65205063fe2cb5376a1fc  src/utils/color_cache_utils.c
ac8d9815486e0f9dfe2d32d921a91f6925823b46  src/utils/color_cache_utils.h
3630a293bfc4a3f59e1993dc81c1c95144fe214e  src/utils/endian_inl_utils.h
9286d3715a053d74d75ce5ec2b086763ac681f7d  src/utils/filters_utils.c
8e9418df2159c30d42a57555a9e63645b65d7075  src/utils/filters_utils.h
1710063f89595f547e6b30ac6d75036083743c39  src/utils/huffman_encode_utils.c
4252e8234716f650ac73edbb793c7ed7ab6f8f9d  src/utils/huffman_encode_utils.h
b3f93a0f057303664e910a3a6b5e3257c8ad7d1d  src/utils/huffman_utils.c
5e19a7e2c2a00d6090be4b21952383ee390eeb11  src/utils/huffman_utils.h
6251db19d10bfe6432551f9dd4f3270f9febb5c3  src/utils/palette.c
417c61fa5ea8e1649ff1bce8348adfda88ae8bde  src/utils/palette.h
b42aa1b37789b2b392f6ebdb6f5af52b4b1ee920  src/utils/quant_levels_dec_utils.c
327f19f3365e249894976e3ce78acf6e5737f0b1  src/utils/quant_levels_dec_utils.h
549417e0241ee531273d3aa7e876779ef97c3c29  src/utils/quant_levels_utils.c
9ee3ea0075c660b8b57ee83545a1bacba705ff11  src/utils/quant_levels_utils.h
56380610fa81117fe9a90e9dbc596d6f191b4cdb  src/utils/random_utils.c
2fbb200257d2c72b2d1956bf73800a4977ae3bec  src/utils/random_utils.h
32dd0af2de07ff951744a34fa3ca06563aefc751  src/utils/rescaler_utils.c
ef201ef86c19966439e9e5982f58c33c0eec7fee  src/utils/rescaler_utils.h
d61a0bb78bda2500cc30f62205f96d1258011ec1  src/utils/thread_utils.c
3575815d9874eb7c6769bb18e3df63facce88d31  src/utils/thread_utils.h
b80bae01251ee9682ff490b1dee9d0d92062fa80  src/utils/utils.c
b2241fbf9bf76114c3550db76ebbf9b24985e282  src/utils/utils.h
1f0d0c22ead35f11cf2ca19935f9c9ad7a7cec0d  src/webp/decode.h
0f5bc2b81f411c572a4c7b8d62599019f02b619d  src/webp/demux.h
ed493932344d85b502072ed76f2bd92a62a84d39  src/webp/encode.h
9b007c8a9d1761394b5e1d42a869de3ae5ea56b9  src/webp/format_constants.h
8fb067e4354555ed4acd3139db54cc4c97cb2b12  src/webp/mux.h
c1bbad39714c73b8ef5145465afbc552831d76c3  src/webp/mux_types.h
549a0a7d2715f4a907913e84777a33309a2cd707  src/webp/types.h
```

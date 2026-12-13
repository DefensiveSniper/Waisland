# Agent Note: 换 embedding 模型后向量库及时重建

Status: implemented

## Problem

`recall` 背后的向量库 `~/.wai/evolve/index.sqlite` 记着建库时的 embedding 指纹(维度 + 端点 + 模型)。
`build_vector_index` 发现指纹变了会整表重算,但这一步只在学习管线里跑,学习管线只在启动后跑一轮(6 小时自动化默认关)。
2026-10-28 发现:向量库还是 text-embedding-3-large(3072 维)建的,设置早已换成 Qwen3-Embedding-0.6B(1024 维),
fact、entity、media、notable 817 条里只有 3 条能被搜到,另有 56 条画像根本没入库。维度不同的向量余弦判 -1,
recall 把它们静默过滤掉,模型只看到「语义未命中」。没重建的原因有三处:

- 设置里保存 embedding 不触发任何重建。
- 学习管线先用 3 秒超时探活;远程端点单条就要 2 到 3.6 秒,早上那轮被判离线,整步跳过。
- 即使探活通过,整表上千条在一次请求里发,端点直接回 400。知识库的 `wk_search.sync_index` 是 32 条一批,所以它重建成功了。

## Decision

**embedding 客户端适配慢端点。** `embed.available()` 探活超时 15 秒;`embed.embed()` 按 32 条一批逐批请求,每批 120 秒超时,
任一批失败整体返回 None(调用方契约不变)。

**整表重建逐批落盘、断点续。** `build_vector_index` 按画像、实体、事件、媒体的顺序每批写入,进度记在 meta 的
`embed_sig_pending`(`{sig, ids}`);中途断了(网络失败、退出应用杀进程),下次只补没写的,全部写完才换上新指纹并清掉进度。
向量库有自己的锁 `~/.wai/evolve/.index.lock`,和学习管线的 `.lock` 分开:十几分钟的重建不挡学习一轮,
同时只有一个进程在写,其余直接跳过。

**三个触发点。** `pipeline.py --reindex` 只做向量库(画像侧整表与知识库页面块,知识库未启用时跳过后者),不调模型。
它在三处被拉起:

- 设置里保存 embedding,且是远程或本地服务已在线时(`EmbeddingService.applyEmbeddingConfig`)。
- 本地 embedding 服务启动后探活成功时(`EmbeddingService.launch`)。
- `recall` 发现有维度和当前查询向量不同的条目时,在后台起一次;本次结果里写明有多少条还是换模型前算的、
  这次搜不到,不让模型把没命中讲成「没有这条记忆」。

学习管线每轮仍照常跑 `build_vector_index`,三者共用同一把锁。

## Consequences

- 换模型后不用等重启:保存设置就开始重建,画像最先恢复可搜。
- 远程端点慢时整表重建要十几分钟(实测约每条 1 秒);期间 recall 只搜得到已重建的部分,并在结果里注明。
- 同维度换模型(如两个 1024 维模型互换)recall 看不出来,靠保存设置时的触发和学习管线的指纹比对。
- 测试:`tools/evolve/test_vector_reindex.py`(32 条切批、首次建库记指纹、换模型后 recall 数出旧条目并触发重建、
  写一批就断时保留进度且不换指纹、续跑只补剩下的、写完换指纹清进度、锁被占时跳过)。

静态博客代码仓。

博客框架: [Valaxy](https://valaxy.site/)

博客主题: [valaxy-theme-yun](https://github.com/YunYouJun/valaxy/tree/main/packages/valaxy-theme-yun)

站点: 

- Home: [Yuier 的个人博客](https://yuier.com)

- GitHub Pages: [Yuier 的个人博客](https://yuier01.github.io/liyuier.github.io/)

创建新文章：

```bash
./add_post.bat <file_name>
```

部署：

提交并推送到 GitHub 的 `master` 分支即可，不再需要推送到部署机上的 Git 仓库：

```bash
git push origin master
# 或执行 .\deploy.bat
```

GitHub Actions 会构建并发布带校验和的构建产物，随后通过签名 webhook 通知部署机拉取。部署步骤、Secrets 配置和排障方法见 [DEPLOY.md](./DEPLOY.md)。

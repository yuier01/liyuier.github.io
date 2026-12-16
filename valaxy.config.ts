import type { UserThemeConfig } from 'valaxy-theme-yun'
import { defineValaxyConfig } from 'valaxy'

// add icons what you will need
const safelist = [
  'i-ri-home-line',
]

// GitHub Pages 仓库现在由 yuier01 拥有，仓库名仍为 liyuier.github.io，
// 因此 Pages 地址是项目站点路径，需要单独使用子路径 base 构建。
const isGitHubPages = process.env.GITHUB_PAGES === 'true'

/**
 * User Config
 */
export default defineValaxyConfig<UserThemeConfig>({
  // site config see site.config.ts

  theme: 'yun',

  vite: {
    base: isGitHubPages ? '/liyuier.github.io/' : '/',
  },

  themeConfig: {
    
    say: {
      enable: true,
      api: 'https://v1.hitokoto.cn',
      hitokoto: {
        enable: true,
        api: 'https://v1.hitokoto.cn',
      }
    },
  },

  unocss: { safelist },
})

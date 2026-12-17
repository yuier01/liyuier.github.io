import type { UserThemeConfig } from 'valaxy-theme-yun'

type YunFooterConfig = NonNullable<UserThemeConfig['footer']>
type YunBeianConfig = NonNullable<YunFooterConfig['beian']>

/**
 * 项目对 Yun 主题配置的扩展。
 */
export interface YuierThemeConfig extends UserThemeConfig {
  footer?: YunFooterConfig & {
    beian?: YunBeianConfig & {
      /**
       * 萌 ICP 备案号，例如：萌ICP备20262321号
       * 链接会根据备案号中的数字自动生成。
       */
      moeIcp?: string
    }
  }
}

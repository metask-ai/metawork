import type { IconName } from "../../components/ui/Icon.tsx";

// Directory display hints only. Connection availability remains Host-owned.
const directory: Partial<
  Record<string, { description: string; icon: IconName; tone: string }>
> = {
  "tencent-docs": {
    description: "查询和读写在线文档、表格。",
    icon: "skill-file",
    tone: "blue",
  },
  baserow: {
    description: "查询在线数据库，读取和维护表格记录。",
    icon: "workbench",
    tone: "mint",
  },
  pixso: {
    description: "读取设计稿、修改图层并按需导出代码。",
    icon: "new-task",
    tone: "violet",
  },
  "baidu-search": {
    description: "查询网页并返回可引用的搜索结果。",
    icon: "search",
    tone: "blue",
  },
  "aliyun-devops": {
    description: "查询工作项、代码和流水线。",
    icon: "terminal",
    tone: "amber",
  },
};
export function connectorPresentation(namespace: string, language: string) {
  const entry = directory[namespace];
  return language === "zh-CN"
    ? entry
    : entry
      ? { ...entry, description: null }
      : undefined;
}

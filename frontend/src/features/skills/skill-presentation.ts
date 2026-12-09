import type { IconName } from "../../components/ui/Icon.tsx";

type SkillPresentation = {
  group: "everyday" | "office" | "creative" | "general";
  icon: IconName;
  tone: string;
  guide?: string;
};
// Display metadata only; never passed as an execution prompt.
const catalog: Partial<Record<string, SkillPresentation>> = {
  "everyday-weekly-report": {
    guide:
      "\u6309\u300c\u672c\u5468\u5b8c\u6210\u300d\u300c\u9047\u5230\u7684\u95ee\u9898\u300d\u300c\u4e0b\u5468\u8ba1\u5212\u300d\u5199\u7b14\u8bb0\u3002\u6bcf\u9879\u4e0b\u4e00\u884c\u5199\u4e00\u6761\uff0c\u6709\u54ea\u9879\u5c31\u586b\u54ea\u9879\u3002",
    group: "everyday",
    icon: "task-list",
    tone: "blue",
  },
  "everyday-schedule": {
    guide:
      "\u6bcf\u884c\u5199\u4e00\u4e2a\u65f6\u95f4\u548c\u4e00\u4ef6\u4e8b\uff0c\u4f8b\u5982\u300c09:30 \u5f00\u4f1a\u300d\u3002\u540c\u4e00\u65f6\u95f4\u7684\u4e8b\u9879\u4f1a\u4fdd\u7559\u539f\u987a\u5e8f\u3002",
    group: "everyday",
    icon: "calendar-days",
    tone: "mint",
  },
  "everyday-follow-up-email": {
    guide:
      "\u586b\u5199\u300c\u79f0\u547c\u300d\u300c\u4e8b\u9879\u300d\u300c\u4e0a\u6b21\u6c9f\u901a\u300d\u300c\u60f3\u786e\u8ba4\u7684\u4e8b\u300d\uff0c\u53ef\u8865\u4e0a\u300c\u7f72\u540d\u300d\u3002",
    group: "everyday",
    icon: "mail",
    tone: "blue",
  },
  "everyday-product-page": {
    guide:
      "\u586b\u5199\u300c\u5546\u54c1\u540d\u300d\u548c\u300c\u5356\u70b9\u300d\u3002\u6709\u9002\u7528\u573a\u666f\u3001\u5c3a\u5bf8\u3001\u6750\u8d28\u6216\u4f7f\u7528\u8bf4\u660e\u65f6\uff0c\u53ef\u4ee5\u8865\u5145\u300c\u9002\u5408\u8c01\u300d\u300c\u89c4\u683c\u300d\u300c\u4f7f\u7528\u8bf4\u660e\u300d\u3002",
    group: "everyday",
    icon: "shopping-bag",
    tone: "amber",
  },
  "everyday-picture-book": {
    guide:
      "\u6bcf\u884c\u5199\u4e00\u9875\u6545\u4e8b\u3002\u60f3\u52a0\u753b\u9762\u5907\u6ce8\u65f6\uff0c\u7528\u300c\uff5c\u300d\u9694\u5f00\u6b63\u6587\u548c\u753b\u9762\u63cf\u8ff0\u3002",
    group: "everyday",
    icon: "book",
    tone: "violet",
  },
  "meeting-notes": {
    guide:
      "\u9010\u884c\u5199\u4f1a\u8bae\u7b14\u8bb0\uff0c\u53ef\u4ee5\u7528\u300c\u8ba8\u8bba\uff1a\u300d\u300c\u51b3\u5b9a\uff1a\u300d\u300c\u5f85\u529e\uff1a\u300d\u5f00\u5934\u6807\u51fa\u7c7b\u522b\u3002",
    group: "office",
    icon: "new-task",
    tone: "blue",
  },
  "creative-image-prompt": {
    guide:
      "\u53ef\u76f4\u63a5\u63cf\u8ff0\u753b\u9762\uff0c\u4e5f\u53ef\u4ee5\u6309\u300c\u4e3b\u4f53\uff1a\u300d\u300c\u573a\u666f\uff1a\u300d\u300c\u98ce\u683c\uff1a\u300d\u300c\u6bd4\u4f8b\uff1a\u300d\u5206\u884c\u8f93\u5165\u3002",
    group: "creative",
    icon: "image",
    tone: "violet",
  },
  "creative-video-storyboard": {
    guide:
      "\u6bcf\u884c\u63cf\u8ff0\u4e00\u4e2a\u753b\u9762\uff0c\u6309\u987a\u5e8f\u751f\u6210\u5206\u955c\u3002\u9ed8\u8ba4\u6bcf\u4e2a\u955c\u5934 3 \u79d2\uff0c\u4e5f\u53ef\u4ee5\u5199\u300c5\u79d2\uff5c\u753b\u9762\u63cf\u8ff0\u300d\u6307\u5b9a\u65f6\u957f\u3002",
    group: "creative",
    icon: "video",
    tone: "violet",
  },
  "creative-video-subtitles": {
    guide:
      "\u6bcf\u884c\u7c98\u8d34\u4e00\u53e5\u53e3\u64ad\u7a3f\uff0c\u9ed8\u8ba4\u6bcf\u53e5 3 \u79d2\u3002\u53ef\u5199\u300c5\u79d2\uff5c\u5b57\u5e55\u300d\u6307\u5b9a\u65f6\u957f\uff0c\u590d\u5236 SRT \u5bfc\u5165\u526a\u8f91\u5de5\u5177\u3002",
    group: "creative",
    icon: "video",
    tone: "blue",
  },
};
export function skillPresentation(invocationName: string): SkillPresentation {
  return (
    catalog[invocationName] ?? {
      group: "general" as const,
      icon: "skill-file" as const,
      tone: "neutral",
    }
  );
}

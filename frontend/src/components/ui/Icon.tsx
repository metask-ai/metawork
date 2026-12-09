import {
  BookOpen,
  Mail,
  Image,
  Video,
  ShoppingBag,
  Activity,
  Archive,
  ArrowLeft,
  ArrowRight,
  ArrowDown,
  ArrowUp,
  Box,
  CalendarDays,
  Check,
  CircleArrowUp,
  ChevronRight,
  ChevronDown,
  Clock3,
  ClipboardList,
  Copy,
  Folder,
  FolderOpen,
  FolderMinus,
  FolderUp,
  FolderX,
  FileText,
  Pencil,
  Pin,
  PinOff,
  FileDiff,
  Layers3,
  LayoutGrid,
  History,
  ListTree,
  LoaderCircle,
  LogOut,
  MessageSquare,
  MessageSquareWarning,
  Minus,
  PanelLeft,
  PanelRight,
  Plus,
  Puzzle,
  Package,
  Paperclip,
  Play,
  Plug,
  Radar,
  RefreshCw,
  Search,
  Download,
  ExternalLink,
  Ellipsis,
  Settings,
  ShieldAlert,
  ShieldCheck,
  Info,
  Square,
  SquarePen,
  Sunrise,
  Terminal,
  TriangleAlert,
  Trash2,
  UserRound,
  X,
  type LucideIcon,
} from "lucide-react";

export type IconName =
  | "more"
  | "sidebar"
  | "workbench"
  | "messages"
  | "update-available"
  | "minimize"
  | "maximize"
  | "restore"
  | "activity"
  | "archive"
  | "sidebar-right"
  | "file-tree"
  | "loading"
  | "logout"
  | "chevron"
  | "chevron-right"
  | "stop"
  | "send"
  | "workspace"
  | "folder-minus"
  | "folder-open"
  | "folder-x"
  | "search"
  | "plus"
  | "settings"
  | "shield"
  | "shield-alert"
  | "info"
  | "history"
  | "arrow-left"
  | "arrow-right"
  | "arrow-down"
  | "close"
  | "warning"
  | "account"
  | "model"
  | "box"
  | "provider"
  | "refresh"
  | "check"
  | "copy"
  | "clock"
  | "new-task"
  | "task-list"
  | "terminal"
  | "skills"
  | "skill-file"
  | "instructions"
  | "file-diff"
  | "upload"
  | "folder-up"
  | "package"
  | "paperclip"
  | "download"
  | "external-link"
  | "trash"
  | "test"
  | "edit"
  | "pin"
  | "pin-off"
  | "scheduled-tasks"
  | "mcp"
  | "calendar-days"
  | "play"
  | "radar"
  | "sunrise"
  | "book"
  | "mail"
  | "image"
  | "video"
  | "shopping-bag"
  | "report";

const icons: Record<IconName, LucideIcon> = {
  book: BookOpen,
  mail: Mail,
  image: Image,
  video: Video,
  "shopping-bag": ShoppingBag,
  "folder-open": FolderOpen,
  "folder-x": FolderX,
  more: Ellipsis,
  sidebar: PanelLeft,
  workbench: LayoutGrid,
  messages: MessageSquare,
  "update-available": CircleArrowUp,
  minimize: Minus,
  maximize: Square,
  restore: Copy,
  activity: Activity,
  archive: Archive,
  "sidebar-right": PanelRight,
  "file-tree": ListTree,
  loading: LoaderCircle,
  logout: LogOut,
  chevron: ChevronDown,
  "chevron-right": ChevronRight,
  stop: Square,
  send: ArrowUp,
  workspace: Folder,
  "folder-minus": FolderMinus,
  search: Search,
  plus: Plus,
  settings: Settings,
  shield: ShieldCheck,
  "shield-alert": ShieldAlert,
  info: Info,
  history: History,
  "arrow-left": ArrowLeft,
  "arrow-right": ArrowRight,
  "arrow-down": ArrowDown,
  close: X,
  warning: TriangleAlert,
  account: UserRound,
  model: Layers3,
  box: Box,
  provider: Plug,
  refresh: RefreshCw,
  check: Check,
  copy: Copy,
  clock: Clock3,
  "new-task": SquarePen,
  "task-list": ClipboardList,
  terminal: Terminal,
  skills: Puzzle,
  "skill-file": FileText,
  instructions: FileText,
  "file-diff": FileDiff,
  upload: FolderUp,
  "folder-up": FolderUp,
  package: Package,
  paperclip: Paperclip,
  download: Download,
  "external-link": ExternalLink,
  trash: Trash2,
  test: Plug,
  edit: Pencil,
  pin: Pin,
  "pin-off": PinOff,
  "scheduled-tasks": Clock3,
  mcp: Plug,
  "calendar-days": CalendarDays,
  play: Play,
  radar: Radar,
  sunrise: Sunrise,
  report: MessageSquareWarning,
};

export function Icon({ name }: { name: IconName }) {
  const Glyph = icons[name];

  return (
    <Glyph
      aria-hidden="true"
      className="h-[1em] w-[1em] shrink-0"
      strokeWidth={1.8}
    />
  );
}

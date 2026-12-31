import {
  Activity,
  AudioLines,
  Archive,
  ArchiveRestore,
  ArrowLeft,
  ArrowRight,
  ArrowDown,
  ArrowUp,
  BookOpen,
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
  Globe,
  Image,
  Video,
  FolderOpen,
  FolderMinus,
  FolderUp,
  FolderX,
  FileText,
  Pencil,
  Pin,
  PinOff,
  FileDiff,
  FoldVertical,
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
  Quote,
  Package,
  Paperclip,
  Pause,
  Play,
  Plug,
  Radar,
  RefreshCw,
  Search,
  Download,
  ExternalLink,
  Ellipsis,
  Eye,
  EyeOff,
  Settings,
  ShieldAlert,
  ShieldCheck,
  Info,
  Square,
  SquareArrowUp,
  SquarePen,
  Sunrise,
  Target,
  Terminal,
  TriangleAlert,
  Trash2,
  UserRound,
  X,
  type LucideIcon,
} from "lucide-react";

type IconName =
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
  | "archive-restore"
  | "sidebar-right"
  | "file-tree"
  | "loading"
  | "logout"
  | "chevron"
  | "chevron-right"
  | "stop"
  | "send"
  | "stop-and-send"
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
  | "quote"
  | "clock"
  | "new-task"
  | "task-list"
  | "terminal"
  | "skills"
  | "skill-file"
  | "instructions"
  | "file-diff"
  | "compact"
  | "upload"
  | "folder-up"
  | "package"
  | "paperclip"
  | "download"
  | "external-link"
  | "globe"
  | "book"
  | "image"
  | "video"
  | "audio"
  | "trash"
  | "test"
  | "edit"
  | "eye"
  | "eye-off"
  | "pin"
  | "pin-off"
  | "scheduled-tasks"
  | "mcp"
  | "calendar-days"
  | "play"
  | "pause"
  | "radar"
  | "goal"
  | "sunrise"
  | "report";

const icons: Record<IconName, LucideIcon> = {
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
  "archive-restore": ArchiveRestore,
  "sidebar-right": PanelRight,
  "file-tree": ListTree,
  loading: LoaderCircle,
  logout: LogOut,
  chevron: ChevronDown,
  "chevron-right": ChevronRight,
  stop: Square,
  send: ArrowUp,
  "stop-and-send": SquareArrowUp,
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
  quote: Quote,
  clock: Clock3,
  "new-task": SquarePen,
  "task-list": ClipboardList,
  terminal: Terminal,
  skills: Puzzle,
  "skill-file": FileText,
  instructions: FileText,
  "file-diff": FileDiff,
  compact: FoldVertical,
  upload: FolderUp,
  "folder-up": FolderUp,
  package: Package,
  paperclip: Paperclip,
  download: Download,
  "external-link": ExternalLink,
  globe: Globe,
  book: BookOpen,
  image: Image,
  video: Video,
  audio: AudioLines,
  trash: Trash2,
  test: Plug,
  edit: Pencil,
  eye: Eye,
  "eye-off": EyeOff,
  pin: Pin,
  "pin-off": PinOff,
  "scheduled-tasks": Clock3,
  mcp: Plug,
  "calendar-days": CalendarDays,
  play: Play,
  pause: Pause,
  radar: Radar,
  goal: Target,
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

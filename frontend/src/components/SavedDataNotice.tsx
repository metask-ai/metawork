import { Icon } from "./ui/Icon.tsx";

/**
 * Says that something the user saved cannot be used now. It offers nothing
 * to press: only the next start reads the file again.
 */
export function SavedDataNotice({ message }: { message: string }) {
  return (
    <div className="task-persistence-error" role="status">
      <Icon name="warning" />
      <div className="confirmation-notice-copy">
        <span>{message}</span>
      </div>
    </div>
  );
}

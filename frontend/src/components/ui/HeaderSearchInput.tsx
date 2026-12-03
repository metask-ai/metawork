import { useRef } from "react";
import { Icon } from "./Icon.tsx";
import { Input } from "./input.tsx";

export function HeaderSearchInput({
  value,
  onChange,
  label,
  clearLabel,
}: {
  value: string;
  onChange: (query: string) => void;
  label: string;
  clearLabel: string;
}) {
  const input = useRef<HTMLInputElement>(null);
  return (
    <div className="management-search ui-control-focus">
      <Icon name="search" />
      <Input
        ref={input}
        type="search"
        aria-label={label}
        placeholder={label}
        value={value}
        onChange={(event) => onChange(event.target.value)}
      />
      {value && (
        <button
          type="button"
          className="focus-ring"
          aria-label={clearLabel}
          onClick={() => {
            onChange("");
            input.current?.focus();
          }}
        >
          <Icon name="close" />
        </button>
      )}
    </div>
  );
}

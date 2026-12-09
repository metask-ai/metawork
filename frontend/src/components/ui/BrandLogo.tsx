import logoHorizontalUrl from "../../../../assets/brand/logo-ui-horizontal.svg?url";
import logoMarkUrl from "../../../../assets/brand/logo-ui-glass.png?url";
import logoWordmarkUrl from "../../../../assets/brand/logo-wordmark.svg?url";

export function BrandLogo({
  label,
  markOnly = false,
  horizontal = false,
}: {
  label: string;
  markOnly?: boolean;
  horizontal?: boolean;
}) {
  if (horizontal)
    return (
      <span
        className="brand-logo brand-logo-horizontal"
        role="img"
        aria-label={label}
      >
        <img src={logoHorizontalUrl} alt="" />
      </span>
    );
  return (
    <span className="brand-logo" role="img" aria-label={label}>
      <img src={logoMarkUrl} alt="" />
      {!markOnly && (
        <span
          className="brand-logo-wordmark"
          aria-hidden="true"
          style={{ maskImage: `url("${logoWordmarkUrl}")` }}
        />
      )}
    </span>
  );
}

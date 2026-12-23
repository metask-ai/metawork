/**
 * The signed-in account's name, and beside it the VIP level the Host has
 * learned. A level that is not known shows nothing: it is not level 0.
 * Whether a long name wraps or is cut is each view's; the level stays whole.
 */
export function AccountName({
  name,
  vipLevel,
}: {
  name: string;
  vipLevel: number | null;
}) {
  return (
    <div className="account-name">
      <strong title={name}>{name}</strong>
      {vipLevel !== null && (
        <span className="account-vip-level">VIP{vipLevel}</span>
      )}
    </div>
  );
}

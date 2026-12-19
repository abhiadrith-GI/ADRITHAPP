import { NextRequest, NextResponse } from "next/server";

/**
 * Extra protection for every route that changes data or spends AI money.
 *
 * Browsers always send an "Origin" header on a POST. If it names a different
 * website than this one, the request was triggered from another site (for
 * example a hidden form on a bad page) and is refused before anything runs.
 * A request with no Origin header (a script, curl, a server) is not a browser
 * acting on someone's behalf, so it passes here and still has to sign in.
 *
 * This is a second lock. The real locks are the sign-in cookie rules
 * (SameSite) and the database rules; this only closes the door earlier.
 */
export function rejectCrossOrigin(req: NextRequest): NextResponse | null {
  const origin = req.headers.get("origin");
  if (!origin) return null;

  let originHost: string;
  try {
    originHost = new URL(origin).host.toLowerCase();
  } catch {
    return NextResponse.json({ error: "Request blocked." }, { status: 403 });
  }

  const allowed = new Set(
    [req.headers.get("host"), req.headers.get("x-forwarded-host"), req.nextUrl.host]
      .filter((h): h is string => Boolean(h))
      .map((h) => h.split(",")[0].trim().toLowerCase())
  );
  if (allowed.has(originHost)) return null;

  return NextResponse.json({ error: "Request blocked." }, { status: 403 });
}

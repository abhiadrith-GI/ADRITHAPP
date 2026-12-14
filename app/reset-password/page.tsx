"use client";

import { Suspense, useEffect, useState } from "react";
import Link from "next/link";
import { useRouter, useSearchParams } from "next/navigation";
import { createClient } from "@/lib/supabase/client";
import { PageBackground } from "@/components/page-background";
import { AdrithLogo } from "@/components/adrith-logo";

const inputClass = "w-full rounded-md border border-neutral-300 px-3 py-2 text-sm";
const buttonClass = "mt-2 rounded-md bg-neutral-900 px-3 py-2 text-sm font-medium text-white disabled:opacity-50";

type Stage = "checking" | "confirm" | "ready" | "needLink";

function ResetPasswordForm() {
  const router = useRouter();
  const params = useSearchParams();

  const tokenHash = params.get("token_hash");
  const linkType = params.get("type");
  const urlErrorCode = params.get("error_code");

  const [stage, setStage] = useState<Stage>("checking");
  const [notice, setNotice] = useState<string | null>(null);

  const [email, setEmail] = useState("");
  const [code, setCode] = useState("");
  const [password, setPassword] = useState("");
  const [confirmPassword, setConfirmPassword] = useState("");
  const [error, setError] = useState<string | null>(null);
  const [loading, setLoading] = useState(false);
  const [done, setDone] = useState(false);

  // Work out what state the page was opened in. A reset email can arrive in
  // three shapes: an error (link already used or expired), a token_hash link
  // (needs one tap to confirm, so email scanners that pre-open links cannot
  // use it up), or a normal session (the older link style).
  useEffect(() => {
    let cancelled = false;
    (async () => {
      if (urlErrorCode) {
        if (!cancelled) {
          setNotice(
            urlErrorCode === "otp_expired"
              ? "This reset link has expired or was already used. Email apps sometimes open links automatically, which uses them up. Enter the 6-digit code from the email below, or request a new link."
              : "This reset link did not work. Request a new one, or use the 6-digit code from the email."
          );
          setStage("needLink");
        }
        return;
      }
      if (tokenHash && linkType === "recovery") {
        if (!cancelled) setStage("confirm");
        return;
      }
      const supabase = createClient();
      const { data } = await supabase.auth.getSession();
      if (cancelled) return;
      if (data.session) {
        setStage("ready");
      } else {
        // The client may still be exchanging a link code - give it a moment.
        setTimeout(async () => {
          const again = await supabase.auth.getSession();
          if (!cancelled) setStage(again.data.session ? "ready" : "needLink");
        }, 1500);
      }
    })();
    return () => {
      cancelled = true;
    };
  }, [tokenHash, linkType, urlErrorCode]);

  async function confirmLink() {
    setError(null);
    setLoading(true);
    const supabase = createClient();
    const { error: verifyError } = await supabase.auth.verifyOtp({ token_hash: tokenHash!, type: "recovery" });
    setLoading(false);
    if (verifyError) {
      setNotice("This reset link has expired or was already used. Request a new one, or use the 6-digit code from the email.");
      setStage("needLink");
      return;
    }
    setStage("ready");
  }

  async function submitCode(e: React.FormEvent) {
    e.preventDefault();
    setError(null);
    setLoading(true);
    const supabase = createClient();
    const { error: verifyError } = await supabase.auth.verifyOtp({
      email: email.trim(),
      token: code.trim(),
      type: "recovery",
    });
    setLoading(false);
    if (verifyError) {
      setError("That code is wrong or has expired. Request a new reset email and use the newest code.");
      return;
    }
    setStage("ready");
  }

  async function submitPassword(e: React.FormEvent) {
    e.preventDefault();
    setError(null);

    if (password.length < 8) {
      setError("Password needs to be at least 8 characters.");
      return;
    }
    if (password !== confirmPassword) {
      setError("Passwords don't match.");
      return;
    }

    setLoading(true);
    const supabase = createClient();
    const { error: updateError } = await supabase.auth.updateUser({ password });
    setLoading(false);

    if (updateError) {
      setError(
        updateError.message.toLowerCase().includes("session")
          ? "This reset link has expired or was already used - request a new one."
          : updateError.message
      );
      return;
    }
    await supabase.auth.signOut();
    setDone(true);
    setTimeout(() => router.push("/login"), 2000);
  }

  return (
    <main className="relative flex min-h-screen flex-col justify-center overflow-hidden px-6">
      <PageBackground src="/backgrounds/login-landing.jpg" />

      <div className="relative z-10 mx-auto w-full max-w-sm">
        <div className="mb-6 flex items-center gap-2">
          <AdrithLogo className="h-6 w-auto" />
          <span className="text-sm font-bold tracking-[0.2em]">ADRITH</span>
        </div>
        <h1 className="mb-1 text-xl font-semibold">Set a new password</h1>

        {done ? (
          <p className="mt-4 rounded-md bg-neutral-100 px-3 py-2 text-sm text-neutral-700">
            Password updated - taking you to log in…
          </p>
        ) : stage === "checking" ? (
          <p className="mt-4 text-sm text-[var(--adrith-dim-2)]">Checking your reset link…</p>
        ) : stage === "confirm" ? (
          <>
            <p className="mb-6 text-sm text-[var(--adrith-dim-2)]">Tap the button to confirm this reset and choose a new password.</p>
            {error && <p className="mb-2 text-sm text-red-600">{error}</p>}
            <button type="button" onClick={confirmLink} disabled={loading} className={buttonClass}>
              {loading ? "Checking…" : "Continue"}
            </button>
          </>
        ) : stage === "needLink" ? (
          <>
            {notice && <p className="mt-2 mb-4 rounded-md bg-neutral-100 px-3 py-2 text-sm text-neutral-700">{notice}</p>}
            <form onSubmit={submitCode} className="flex flex-col gap-4">
              <div>
                <label htmlFor="email" className="mb-1 block text-sm font-medium">
                  Email
                </label>
                <input id="email" type="email" required value={email} onChange={(e) => setEmail(e.target.value)} className={inputClass} />
              </div>
              <div>
                <label htmlFor="code" className="mb-1 block text-sm font-medium">
                  6-digit code from the email
                </label>
                <input
                  id="code"
                  inputMode="numeric"
                  autoComplete="one-time-code"
                  required
                  maxLength={10}
                  value={code}
                  onChange={(e) => setCode(e.target.value)}
                  className={inputClass}
                />
              </div>
              {error && <p className="text-sm text-red-600">{error}</p>}
              <button type="submit" disabled={loading} className={buttonClass}>
                {loading ? "Checking…" : "Use this code"}
              </button>
            </form>
            <p className="mt-6 text-sm">
              <Link href="/forgot-password" className="underline">
                Request a new reset email
              </Link>
            </p>
          </>
        ) : (
          <>
            <p className="mb-6 text-sm text-[var(--adrith-dim-2)]">Choose a new password for your account.</p>
            <form onSubmit={submitPassword} className="flex flex-col gap-4">
              <div>
                <label htmlFor="password" className="mb-1 block text-sm font-medium">
                  New password
                </label>
                <input
                  id="password"
                  type="password"
                  required
                  autoComplete="new-password"
                  value={password}
                  onChange={(e) => setPassword(e.target.value)}
                  className={inputClass}
                />
              </div>
              <div>
                <label htmlFor="confirmPassword" className="mb-1 block text-sm font-medium">
                  Confirm new password
                </label>
                <input
                  id="confirmPassword"
                  type="password"
                  required
                  autoComplete="new-password"
                  value={confirmPassword}
                  onChange={(e) => setConfirmPassword(e.target.value)}
                  className={inputClass}
                />
              </div>
              {error && <p className="text-sm text-red-600">{error}</p>}
              <button type="submit" disabled={loading} className={buttonClass}>
                {loading ? "Updating…" : "Update password"}
              </button>
            </form>
          </>
        )}
      </div>
    </main>
  );
}

export default function ResetPasswordPage() {
  return (
    <Suspense fallback={null}>
      <ResetPasswordForm />
    </Suspense>
  );
}

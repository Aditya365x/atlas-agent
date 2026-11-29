"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import { api, ApiError, auth, type Info } from "@/lib/api";
import BlurText from "./bits/BlurText";
import ShinyText from "./bits/ShinyText";
import Threads from "./bits/Threads";
import Logo from "./Logo";

type Token = { access_token: string; email: string };

// Minimal typing for Google Identity Services (https://accounts.google.com/gsi/client)
type GoogleIdentity = {
  initialize(options: { client_id: string; callback: (r: { credential: string }) => void; cancel_on_tap_outside?: boolean }): void;
  renderButton(el: HTMLElement, options: Record<string, string | number>): void;
};
declare global {
  interface Window {
    google?: { accounts: { id: GoogleIdentity } };
  }
}

function loadGoogleIdentity(): Promise<GoogleIdentity> {
  if (window.google?.accounts?.id) return Promise.resolve(window.google.accounts.id);
  return new Promise((resolve, reject) => {
    let script = document.getElementById("gsi-client") as HTMLScriptElement | null;
    if (!script) {
      script = document.createElement("script");
      script.id = "gsi-client";
      script.src = "https://accounts.google.com/gsi/client";
      script.async = true;
      document.head.appendChild(script);
    }
    script.addEventListener("load", () => (window.google ? resolve(window.google.accounts.id) : reject(new Error("Google sign-in failed to load"))));
    script.addEventListener("error", () => reject(new Error("Could not load Google sign-in. Check your connection or ad blocker.")));
  });
}

export default function AuthScreen({ onAuthed }: { onAuthed: () => void }) {
  const [mode, setMode] = useState<"login" | "register">("login");
  const [email, setEmail] = useState("");
  const [password, setPassword] = useState("");
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  // Sign-in methods the server offers (null until /v1/info answers, so no form flashes up in Google-only mode)
  const [methods, setMethods] = useState<{ google: string | null; password: boolean } | null>(null);
  const googleClientId = methods?.google ?? null;
  const googleRef = useRef<HTMLDivElement>(null);

  const go = useCallback(
    async (path: string, body: object) => {
      setBusy(true);
      setError(null);
      try {
        const res = await api<Token>(path, { method: "POST", body: JSON.stringify(body) });
        auth.save(res.access_token, res.email);
        onAuthed();
      } catch (err) {
        setError(err instanceof ApiError ? err.message : "Something went wrong. Try again.");
      } finally {
        setBusy(false);
      }
    },
    [onAuthed],
  );

  // The server decides which sign-in methods exist (GOOGLE_CLIENT_ID, PASSWORD_LOGIN): no frontend rebuild needed.
  useEffect(() => {
    api<Info>("/v1/info")
      .then((info) => setMethods({ google: info.google_client_id || null, password: info.password_login ?? true }))
      .catch(() => setMethods({ google: null, password: true }));
  }, []);

  useEffect(() => {
    if (!googleClientId) return;
    let cancelled = false;
    loadGoogleIdentity()
      .then((gsi) => {
        const el = googleRef.current;
        if (cancelled || !el) return;
        gsi.initialize({ client_id: googleClientId, callback: ({ credential }) => go("/v1/auth/google", { credential }), cancel_on_tap_outside: true });
        gsi.renderButton(el, { theme: "filled_black", size: "large", shape: "pill", text: "continue_with", logo_alignment: "center", width: Math.min(400, el.offsetWidth || 340) });
      })
      .catch((e: Error) => !cancelled && setError(e.message));
    return () => {
      cancelled = true;
    };
  }, [googleClientId, go]);

  function switchMode(next: "login" | "register") {
    setMode(next);
    setError(null);
  }

  return (
    <main className="auth">
      <div className="auth-bg" aria-hidden>
        <Threads color="#ffffff" amplitude={1.1} distance={0.2} lineCount={26} speed={0.35} enableMouseInteraction opacity={0.55} />
      </div>

      <section className="auth-card">
        <div className="logo-big"><Logo size={52} /></div>
        <div className="auth-title" role="heading" aria-level={1}>
          <BlurText text="Atlas" animateBy="letters" delay={60} direction="top" />
        </div>
        <div className="tagline">
          <ShinyText text="The agent that does the work, and shows its route." color="#8a8a8a" shineColor="#ffffff" speed={3} />
        </div>

        {googleClientId && <div ref={googleRef} className="google-btn" aria-label="Continue with Google" />}
        {googleClientId && methods?.password && <div className="divider">or</div>}
        {methods && !methods.google && !methods.password && (
          <div className="error-box" role="alert">Sign-in is not set up yet: the server needs a GOOGLE_CLIENT_ID.</div>
        )}

        {methods?.password && (
        <form
          className="auth-form"
          onSubmit={(e) => {
            e.preventDefault();
            go(`/v1/auth/${mode}`, { email, password });
          }}
        >
          <label className="sr-only" htmlFor="email">Email</label>
          <input id="email" className="input" type="email" required autoComplete="email" placeholder="Email address" value={email} onChange={(e) => setEmail(e.target.value)} />
          <label className="sr-only" htmlFor="password">Password</label>
          <input
            id="password"
            className="input"
            type="password"
            required
            minLength={8}
            placeholder="Password (8+ characters)"
            autoComplete={mode === "register" ? "new-password" : "current-password"}
            value={password}
            onChange={(e) => setPassword(e.target.value)}
          />
          <button className="btn btn-primary" disabled={busy}>
            {busy ? "One moment…" : mode === "register" ? "Create account" : "Log in"}
          </button>
          <div className="auth-switch" style={{ textAlign: "center" }}>
            {mode === "register" ? "Already have an account? " : "New to Atlas? "}
            <button type="button" onClick={() => switchMode(mode === "register" ? "login" : "register")}>
              {mode === "register" ? "Log in" : "Sign up"}
            </button>
          </div>
        </form>
        )}

        {error && <div className="error-box" role="alert" style={{ marginTop: 14 }}>{error}</div>}

        <div className="features">
          <span>Web research</span>
          <span>Python sandbox</span>
          <span>RAG over your files</span>
          <span>MCP server</span>
          <span>Self-review</span>
        </div>
      </section>
      <div className="auth-foot">Your conversations and files are private to your account and saved between sessions.</div>
    </main>
  );
}

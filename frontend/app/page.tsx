"use client";

import { useEffect, useState } from "react";
import AuthScreen from "@/components/AuthScreen";
import ChatApp from "@/components/ChatApp";
import { auth } from "@/lib/api";

export default function Home() {
  const [authed, setAuthed] = useState<boolean | null>(null);

  useEffect(() => {
    setAuthed(!!auth.token);
    const onLogout = () => setAuthed(false);
    // Another tab logged out or into a different account: reload so this tab never shows one user's
    // chats while sending another user's token.
    const onStorage = (e: StorageEvent) => {
      if (e.key === null || e.key === "atlas.token") window.location.reload();
    };
    window.addEventListener("atlas:logout", onLogout);
    window.addEventListener("storage", onStorage);
    return () => {
      window.removeEventListener("atlas:logout", onLogout);
      window.removeEventListener("storage", onStorage);
    };
  }, []);

  if (authed === null) return null;
  return authed ? <ChatApp onLogout={() => setAuthed(false)} /> : <AuthScreen onAuthed={() => setAuthed(true)} />;
}

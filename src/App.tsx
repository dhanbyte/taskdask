import { CircleHelp, ExternalLink, ShieldCheck } from "lucide-react";
import { useState, type ReactNode } from "react";
import { useAuth } from "./lib/auth";
import { isSupabaseReady } from "./lib/supabase";
import type { UserProfile } from "./lib/types";
import { LoginScreen } from "./components/LoginScreen";
import { Workspace } from "./components/Workspace";

const demoProfile: UserProfile = { uid: "demo-user", name: "Demo account", role: "admin", active: true, clientIds: [] };

export default function App() {
  const authState = useAuth();
  const [demoMode, setDemoMode] = useState(false);

  if (demoMode) return <Workspace user={{ email: "demo@parceldesk.local" }} profile={demoProfile} onLogout={async () => setDemoMode(false)} demoMode />;
  if (!isSupabaseReady()) {
    if (authState.loading) return <div className="loading-screen"><span className="loader-mark" /><p>Opening your workspace…</p></div>;
    if (!authState.user || !authState.profile) return <LoginScreen onLogin={authState.login} onResendConfirmation={authState.resendConfirmation} onDemo={() => setDemoMode(true)} localDemoMode />;
    return <Workspace user={authState.user} profile={authState.profile} onLogout={authState.logout} demoMode />;
  }
  if (authState.loading) return <div className="loading-screen"><span className="loader-mark" /><p>Opening your workspace…</p></div>;
  if (authState.error) return <SetupCard icon={<CircleHelp size={22} />} title="Could not load your access" text={`Supabase access could not be loaded. ${authState.error}`} detail={authState.user ? `Signed-in UID: ${authState.user.uid}` : undefined} onRetry={authState.user ? authState.retryProfile : undefined} onLogout={authState.user ? authState.logout : undefined} onDemo={() => setDemoMode(true)} />;
  if (!authState.user) return <LoginScreen onLogin={authState.login} onResendConfirmation={authState.resendConfirmation} onDemo={() => setDemoMode(true)} />;
  if (!authState.profile) {
    return <SetupCard icon={<ShieldCheck size={22} />} title="Access profile needs setup" text="Create an active Supabase profile for this user with the correct role and client assignment, then retry the access check." detail={`Signed-in UID: ${authState.user.uid}`} onRetry={authState.retryProfile} onLogout={authState.logout} onDemo={() => setDemoMode(true)} />;
  }
  return <Workspace user={authState.user} profile={authState.profile} onLogout={authState.logout} />;
}

function SetupCard({ icon, title, text, detail, onRetry, onLogout, onDemo }: { icon: ReactNode; title: string; text: string; detail?: string; onRetry?: () => Promise<void>; onLogout?: () => Promise<void>; onDemo?: () => void }) {
  const [logoutError, setLogoutError] = useState("");

  async function handleLogout() {
    setLogoutError("");
    try {
      await onLogout?.();
    } catch (error) {
      setLogoutError(error instanceof Error ? error.message : "Could not sign out. Please try again.");
    }
  }

  return (
    <main className="setup-page">
      <section className="setup-card">
        <span className="setup-icon">{icon}</span>
        <span className="eyebrow">PARCEL DESK SETUP</span>
        <h1>{title}</h1>
        <p>{text}</p>
        {detail ? <code className="setup-code">{detail}</code> : null}
        <a href="https://supabase.com/dashboard" target="_blank" rel="noreferrer" className="button button-primary">Open Supabase Dashboard <ExternalLink size={15} /></a>
        {logoutError ? <div className="form-error" role="alert">{logoutError}</div> : null}
        {onRetry ? <button className="button button-secondary setup-demo-button" type="button" onClick={() => void onRetry()}>Retry access check</button> : null}
        {onLogout ? <button className="button button-secondary setup-demo-button" type="button" onClick={() => void handleLogout()}>Sign out</button> : null}
        {onDemo ? <button className="button button-secondary setup-demo-button" type="button" onClick={onDemo}>Open demo workspace</button> : null}
        <small>See README.md for the database and account setup steps.</small>
      </section>
    </main>
  );
}

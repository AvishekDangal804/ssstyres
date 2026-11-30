"use client";

import Link from "next/link";
import { usePathname } from "next/navigation";
import { PhoneIcon } from "@/components/BrandIcons";
import styles from "./MobileActionBar.module.css";

// Phones only (hidden by CSS above 719px): the two things a trade visitor
// most often wants -- call the warehouse, or apply for an account -- kept
// in thumb reach on every page instead of only in the header menu and the
// footer band. Not shown on the pages that already are those actions.
const HIDDEN_ON = ["/dealer", "/contact"];

export default function MobileActionBar() {
  const pathname = usePathname();
  if (HIDDEN_ON.some((p) => pathname === p || pathname.startsWith(`${p}/`))) {
    return null;
  }

  return (
    <>
      {/* Reserves the bar's height at the end of the page so it never
          covers the last lines of the footer. */}
      <div className={styles.spacer} aria-hidden="true" />
      <nav className={styles.bar} aria-label="Quick actions">
        <a href="tel:0391165787" className={styles.call}>
          <PhoneIcon />
          <span>Call</span>
        </a>
        <Link href="/dealer" className={styles.apply}>
          Become a dealer
          <span aria-hidden="true">→</span>
        </Link>
      </nav>
    </>
  );
}

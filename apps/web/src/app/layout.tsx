import type { Metadata, Viewport } from "next";
import localFont from "next/font/local";
import { PRODUCT_NAME } from "@avalia/shared";
import "./globals.css";

const geistSans = localFont({
  src: "./fonts/GeistVF.woff",
  variable: "--font-geist-sans",
  weight: "100 900",
});

export const metadata: Metadata = {
  title: { default: PRODUCT_NAME, template: `%s · ${PRODUCT_NAME}` },
  description: "Pedidos de avaliação no Google pelo WhatsApp, no automático.",
};

export const viewport: Viewport = {
  width: "device-width",
  initialScale: 1,
  themeColor: "#ffffff",
};

export default function RootLayout({ children }: Readonly<{ children: React.ReactNode }>) {
  return (
    <html lang="pt-BR">
      <body className={`${geistSans.variable} min-h-dvh bg-background font-sans text-foreground antialiased`}>
        {children}
      </body>
    </html>
  );
}

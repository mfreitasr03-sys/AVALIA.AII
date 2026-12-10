/** @type {import('next').NextConfig} */
const nextConfig = {
  // packages/shared é publicado como TypeScript puro dentro do monorepo
  transpilePackages: ["@avalia/shared"],
  experimental: {
    // Importação de CSV envia o arquivo (até 1 MB) para a Server Action.
    serverActions: { bodySizeLimit: "2mb" },
  },
};

export default nextConfig;

/** @type {import('next').NextConfig} */
const nextConfig = {
  // packages/shared é publicado como TypeScript puro dentro do monorepo
  transpilePackages: ["@anota/shared"],
};

export default nextConfig;

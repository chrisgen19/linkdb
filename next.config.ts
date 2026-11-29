import type { NextConfig } from "next";

const nextConfig: NextConfig = {
  // The Dockerfile ships only the traced standalone server, not node_modules.
  output: 'standalone',
  images: {
    remotePatterns: [
      {
        protocol: 'https',
        hostname: '**',
      },
    ],
  },
};

export default nextConfig;

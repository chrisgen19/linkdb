import type { NextConfig } from "next";

const nextConfig: NextConfig = {
  // Standalone only for the Docker image (its build stage sets NEXT_OUTPUT), so Vercel
  // and `npm start` keep the default output.
  output: process.env.NEXT_OUTPUT === 'standalone' ? 'standalone' : undefined,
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
